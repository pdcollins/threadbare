@preconcurrency import ActivityKit
import ArticleArchiver
import AudioReader
import BackgroundTasks
import Foundation
import HNCore
import Network
import Observation
import OfflineStorage
import UIKit

public struct StoryNavigationTarget: Equatable, Sendable {
    public let storyID: Int
    public let openComments: Bool
    public let targetCommentID: Int?
    public let targetHighlightQuote: String?
    public let nonce: UUID

    public init(
        storyID: Int,
        openComments: Bool,
        targetCommentID: Int? = nil,
        targetHighlightQuote: String? = nil,
        nonce: UUID = UUID()
    ) {
        self.storyID = storyID
        self.openComments = openComments
        self.targetCommentID = targetCommentID
        self.targetHighlightQuote = targetHighlightQuote
        self.nonce = nonce
    }
}

/// Central dependency container shared across the app via SwiftUI `.environment()`.
@MainActor
@Observable
public final class AppContainer {
    public let database: DatabaseManager
    public let fileStore: ArchiveFileStore
    public let repository: StoryRepository
    public let firebase: FirebaseHNClient
    public let algolia: AlgoliaHNClient
    public let archiver: ArticleArchiver
    public let syncCoordinator: OfflineSyncCoordinator
    public let backgroundSync: BackgroundSyncManager
    public let cloudSync: PrivateCloudSyncManager
    public let audioReader: AudioReaderController

    public var downloadSettings: DownloadSettings {
        didSet {
            persistDownloadSettings()
            if !isApplyingCloudSync {
                markSyncedSettingsModified()
            }
        }
    }
    public var typography: ReaderTypographySettings {
        didSet {
            persistTypography()
            if !isApplyingCloudSync {
                markSyncedSettingsModified()
            }
        }
    }
    public var iCloudSyncEnabled: Bool {
        didSet {
            UserDefaults.standard.set(iCloudSyncEnabled, forKey: "iCloudSyncEnabled")
            Task { await cloudSync.setEnabled(iCloudSyncEnabled) }
            if iCloudSyncEnabled {
                scheduleAutoCloudSync(delaySeconds: 0.5)
            }
        }
    }

    public var activeSyncProgress: SyncProgress?
    public let stageAnimator = StoryStageAnimator()
    public var intelligenceAvailability: IntelligenceAvailability = .unsupportedOS
    public var activeFeed: FeedType = .top
    public var isOnline: Bool = true
    public var cachedFeedStories: [FeedType: [Story]] = [:]
    public var loadedFeedsInSession: Set<FeedType> = []
    public var pendingNavigationTarget: StoryNavigationTarget?
    public var lastCloudSyncDate: Date?
    public var libraryRevision: Int = 0
    var activeFlightPackActivity: Activity<FlightPackActivityAttributes>?
    var lastActivityKey: String = ""
    var lastActivityPhaseRank: Int = -1
    var lastActivityCompleted: Int = 0
    var lastActivityUpdateDate: Date = .distantPast
    var activeFlightPackTask: Task<Void, Never>?
    var pendingFlightPackToken: UUID?
    var pendingFlightPackCountOverride: Int?
    var inFlightStoryTasks: [Int: Task<Void, Never>] = [:]
    var libraryNotifyDebounceTask: Task<Void, Never>?
    var settingsPersistWorkItem: DispatchWorkItem?
    var predictivePrefetchTask: Task<Void, Never>?
    var autoCloudSyncTask: Task<Void, Never>?
    var widgetReloadTask: Task<Void, Never>?
    var isApplyingCloudSync = false
    private let pathMonitor = NWPathMonitor()
    nonisolated private static let systemWorkQueue = DispatchQueue(label: "com.threadbare.system-work", qos: .utility)

    public init() {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.example.threadbare"
        let appGroupID = "group.\(bundleID)"
        let preferredDir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]

        let (resolvedDatabase, resolvedFileStore) = Self.openStorage(preferredDirectory: preferredDir)
        self.database = resolvedDatabase
        self.fileStore = resolvedFileStore
        self.repository = StoryRepository(database: resolvedDatabase)
        self.firebase = FirebaseHNClient()
        self.algolia = AlgoliaHNClient()
        self.archiver = ArticleArchiver(fileStore: resolvedFileStore)
        self.syncCoordinator = OfflineSyncCoordinator(
            firebase: firebase,
            algolia: algolia,
            archiver: archiver,
            repository: repository,
            fileStore: resolvedFileStore,
            database: resolvedDatabase,
            onStoryArchived: { story, archive in
                try? await SpotlightIndexer.index(story: story, archive: archive)
            }
        )
        self.backgroundSync = BackgroundSyncManager(bundleIdentifier: bundleID)
        let iCloudFlag = UserDefaults.standard.bool(forKey: "iCloudSyncEnabled")
        self.iCloudSyncEnabled = iCloudFlag
        self.cloudSync = PrivateCloudSyncManager(
            containerIdentifier: "iCloud.\(bundleID)",
            isEnabled: iCloudFlag
        )
        self.audioReader = AudioReaderController()
        self.downloadSettings = Self.loadDecoded(DownloadSettings.self, key: "downloadSettings") ?? DownloadSettings()
        self.typography = Self.loadDecoded(ReaderTypographySettings.self, key: "readerTypography") ?? ReaderTypographySettings()
        self.stageAnimator.setCompletionHandler { [weak self] in
            self?.notifyLibraryChanged()
        }
        startNetworkMonitor()
        refreshIntelligenceAvailabilityIfNeeded()
        warmUpBackgroundAssets()
    }

    private func warmUpBackgroundAssets() {
        // Defer heavy Audio/MobileAsset XPC daemon cold-starts until after initial launch & scrolling
        // so the first few seconds of interaction stay completely responsive.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            UIImpactFeedbackGenerator(style: .medium).prepare()
            UISelectionFeedbackGenerator().prepare()

            try? await Task.sleep(for: .seconds(5.0))
            guard let self else { return }
            self.audioReader.warmUpInBackground()
        }
    }

    public func refreshIntelligenceAvailabilityIfNeeded() {
        Self.queryIntelligenceAvailabilityOffMain { [weak self] availability in
            Task { @MainActor [weak self] in
                self?.intelligenceAvailability = availability
            }
        }
    }

    /// Schedules background refresh/archive tasks off the main thread and outside the Swift cooperative pool.
    public func scheduleBackgroundTasksAsync() {
        Self.dispatchBackgroundTaskScheduling(settings: downloadSettings, bgSync: backgroundSync)
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.isOnline = online
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.threadbare.networkmonitor", qos: .utility))
    }

    private static func loadDecoded<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func openStorage(preferredDirectory: URL) -> (DatabaseManager, ArchiveFileStore) {
        let fallbackDir = FileManager.default.temporaryDirectory.appendingPathComponent("Threadbare", isDirectory: true)
        for directory in [preferredDirectory, fallbackDir] {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let dbURL = directory.appendingPathComponent("threadbare.sqlite")
                migrateLegacyDatabaseIfNeeded(in: directory, destination: dbURL)
                let database = try DatabaseManager(databaseURL: dbURL)
                let fileStore = try ArchiveFileStore(baseDirectory: directory)
                return (database, fileStore)
            } catch {
                continue
            }
        }
        fatalError("Unable to initialize Threadbare SQLite storage in Application Support or temporary directory.")
    }

    private static func migrateLegacyDatabaseIfNeeded(in directory: URL, destination: URL) {
        let fileManager = FileManager.default
        let legacyDB = directory.appendingPathComponent("offlinehn.sqlite")
        guard !fileManager.fileExists(atPath: destination.path),
              fileManager.fileExists(atPath: legacyDB.path) else { return }
        for suffix in ["", "-wal", "-shm"] {
            let source = directory.appendingPathComponent("offlinehn.sqlite\(suffix)")
            let target = directory.appendingPathComponent("threadbare.sqlite\(suffix)")
            if fileManager.fileExists(atPath: source.path) {
                try? fileManager.moveItem(at: source, to: target)
            }
        }
    }

    public var processingSymbolName: String {
        let useAI = downloadSettings.enableOnDeviceIntelligenceCleaning && intelligenceAvailability.isAvailable
        return useAI ? "sparkles" : "doc.plaintext"
    }

    public func notifyLibraryChanged() {
        libraryNotifyDebounceTask?.cancel()
        libraryRevision += 1
    }

    /// Coalesces rapid per-story completion ticks during bulk sync so the feed list never reloads
    /// repeatedly while scrolling.
    public func scheduleLibraryRefresh() {
        libraryNotifyDebounceTask?.cancel()
        libraryNotifyDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            self?.libraryRevision += 1
        }
    }

    public func navigateToStory(
        id storyID: Int,
        openComments: Bool,
        targetCommentID: Int? = nil,
        targetHighlightQuote: String? = nil
    ) {
        pendingNavigationTarget = StoryNavigationTarget(
            storyID: storyID,
            openComments: openComments,
            targetCommentID: targetCommentID,
            targetHighlightQuote: targetHighlightQuote
        )
    }

    private func persistDownloadSettings() {
        settingsPersistWorkItem?.cancel()
        let work = Self.makeSettingsPersistWorkItem(settings: downloadSettings, bgSync: backgroundSync)
        settingsPersistWorkItem = work
        Self.systemWorkQueue.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    /// Created in a `nonisolated` context so Swift 6 never attaches a `@MainActor` executor
    /// assertion to closures dispatched onto `systemWorkQueue`.
    nonisolated private static func makeSettingsPersistWorkItem(
        settings: DownloadSettings,
        bgSync: BackgroundSyncManager
    ) -> DispatchWorkItem {
        DispatchWorkItem {
            if let data = try? JSONEncoder().encode(settings) {
                UserDefaults.standard.set(data, forKey: "downloadSettings")
            }
            bgSync.scheduleBackgroundTasks(settings: settings)
        }
    }

    nonisolated private static func queryIntelligenceAvailabilityOffMain(
        completion: @escaping @Sendable (IntelligenceAvailability) -> Void
    ) {
        systemWorkQueue.async {
            completion(ArticleIntelligenceCleaner.availability)
        }
    }

    nonisolated private static func dispatchBackgroundTaskScheduling(
        settings: DownloadSettings,
        bgSync: BackgroundSyncManager
    ) {
        systemWorkQueue.async {
            bgSync.scheduleBackgroundTasks(settings: settings)
        }
    }

    private func persistTypography() {
        if let data = try? JSONEncoder().encode(typography) {
            UserDefaults.standard.set(data, forKey: "readerTypography")
        }
    }

    public func markSyncedSettingsModified() {
        UserDefaults.standard.set(Date.now.timeIntervalSince1970, forKey: "threadbare.syncedSettingsUpdatedAt")
        scheduleAutoCloudSync(delaySeconds: 2.5)
    }

    public var localSyncedSettingsUpdatedAt: Date {
        let ts = UserDefaults.standard.double(forKey: "threadbare.syncedSettingsUpdatedAt")
        return ts > 0 ? Date(timeIntervalSince1970: ts) : .distantPast
    }

    public var localReadStateResetAt: Date? {
        let ts = UserDefaults.standard.double(forKey: "threadbare.readStateResetAt")
        return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
    }

    public func recordLocalReadStateReset() {
        UserDefaults.standard.set(Date.now.timeIntervalSince1970, forKey: "threadbare.readStateResetAt")
    }

    // MARK: - Sync Tombstones (prevent iCloud merge from resurrecting local removals)

    private static let tombstonesDefaultsKey = "threadbare.syncTombstones.v1"

    public func loadSyncTombstones() -> SyncTombstones {
        guard let data = UserDefaults.standard.data(forKey: Self.tombstonesDefaultsKey),
              var decoded = try? JSONDecoder().decode(SyncTombstones.self, from: data) else {
            return SyncTombstones()
        }
        decoded.prune(olderThan: Date(timeIntervalSinceNow: -30 * 86_400))
        return decoded
    }

    public func saveSyncTombstones(_ tombstones: SyncTombstones) {
        var pruned = tombstones
        pruned.prune(olderThan: Date(timeIntervalSinceNow: -30 * 86_400))
        if let data = try? JSONEncoder().encode(pruned) {
            UserDefaults.standard.set(data, forKey: Self.tombstonesDefaultsKey)
        }
    }

    public func recordBookmarkChange(storyIDs: [Int], isBookmarked: Bool) {
        var tombstones = loadSyncTombstones()
        for id in storyIDs {
            if isBookmarked {
                tombstones.unbookmarkedIDs.removeValue(forKey: id)
            } else {
                tombstones.unbookmarkedIDs[id] = .now
            }
        }
        saveSyncTombstones(tombstones)
    }

    public func recordReadChange(storyIDs: [Int], isRead: Bool) {
        var tombstones = loadSyncTombstones()
        for id in storyIDs {
            if isRead {
                tombstones.unreadIDs.removeValue(forKey: id)
            } else {
                tombstones.unreadIDs[id] = .now
            }
        }
        saveSyncTombstones(tombstones)
    }

    public func recordHighlightsDeleted(ids: [UUID]) {
        var tombstones = loadSyncTombstones()
        for id in ids {
            tombstones.deletedHighlightIDs[id.uuidString] = .now
        }
        saveSyncTombstones(tombstones)
    }

    public func recordDomainMuteChange(domain: String, isMuted: Bool) {
        let clean = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return }
        var tombstones = loadSyncTombstones()
        if isMuted {
            tombstones.unmutedDomains.removeValue(forKey: clean)
        } else {
            tombstones.unmutedDomains[clean] = .now
        }
        saveSyncTombstones(tombstones)
    }
}

public extension AppContainer {
    /// Immediately starts downloading, sanitizing, and processing posts while the app is open,
    /// submitting an iOS 26+ `BGContinuedProcessingTask` so downloads continue if backgrounded/locked
    /// (with automatic `UIApplication.beginBackgroundTask` fallback if the system declines/delays it).
    func triggerFlightPackDownload(count: Int? = nil) {
        guard activeSyncProgress == nil && !stageAnimator.isBulkCheckingOrBusy else { return }
        predictivePrefetchTask?.cancel()
        predictivePrefetchTask = nil
        let targetCount = count ?? downloadSettings.storiesPerSync
        let token = UUID()
        pendingFlightPackToken = token
        pendingFlightPackCountOverride = targetCount
        activeSyncProgress = SyncProgress(
            phase: .downloading,
            completed: 0,
            total: targetCount,
            currentTitle: "Checking posts..."
        )
        stageAnimator.beginBulkChecking()

        var submittedContinuedTask = false
        if #available(iOS 26.0, *) {
            do {
                try backgroundSync.submitFlightPackTask(title: "Downloading \(targetCount) Posts")
                submittedContinuedTask = true
            } catch {
                submittedContinuedTask = false
            }
        }

        if submittedContinuedTask {
            // If iOS does not launch the continued processing task promptly (e.g. Simulator or thermal limit),
            // automatically fall back to an in-app task protected by `beginBackgroundTask`.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                guard let self, self.pendingFlightPackToken == token else { return }
                self.pendingFlightPackToken = nil
                self.startInAppFlightPackFallback(targetCount: targetCount)
            }
        } else {
            pendingFlightPackToken = nil
            startInAppFlightPackFallback(targetCount: targetCount)
        }
    }

    /// Claims an in-progress user-initiated batch download when iOS launches `BGContinuedProcessingTask`.
    /// Returns `nil` if a fallback download already claimed and started this batch.
    func claimPendingFlightPackCountForBackgroundTask() -> Int? {
        guard pendingFlightPackToken != nil else { return nil }
        pendingFlightPackToken = nil
        return pendingFlightPackCountOverride
    }

    private func startInAppFlightPackFallback(targetCount: Int) {
        let bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "ThreadbareFlightPack") { [weak self] in
            Task { @MainActor [weak self] in
                self?.activeFlightPackTask?.cancel()
            }
        }
        activeFlightPackTask = Task.detached(priority: .utility) { [weak self] in
            defer {
                if bgTaskID != .invalid {
                    Task { @MainActor in UIApplication.shared.endBackgroundTask(bgTaskID) }
                }
            }
            await self?.runFlightPackDownload(interactive: true, storyCountOverride: targetCount, onSystemProgress: nil)
        }
    }

    func cancelFlightPackDownload() {
        pendingFlightPackToken = nil
        pendingFlightPackCountOverride = nil
        activeFlightPackTask?.cancel()
        activeFlightPackTask = nil
        activeSyncProgress = nil
        lastActivityPhaseRank = -1
        lastActivityCompleted = 0
        stageAnimator.resetAll()
        Task {
            try? await repository.repairStaleDownloadingStatuses(fileStore: fileStore)
            await activeFlightPackActivity?.end(nil, dismissalPolicy: .immediate)
            activeFlightPackActivity = nil
            notifyLibraryChanged()
        }
    }

    /// Starts downloading & processing a single story in an app-scoped background task that
    /// survives navigating away from the article reader and shows live progress on the feed row.
    func ensureStoryDownloadStarted(_ story: Story, force: Bool = false) {
        if !force && story.offlineStatus.isAvailableOffline { return }
        guard inFlightStoryTasks[story.id] == nil,
              stageAnimator.currentStage(for: story.id) == nil else { return }

        stageAnimator.reportStage(.downloading(progress: 0.18), for: story.id)
        let storyID = story.id
        inFlightStoryTasks[storyID] = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            var interactiveSettings = await MainActor.run { self.downloadSettings }
            interactiveSettings.wifiOnly = false
            interactiveSettings.respectLowDataMode = false
            interactiveSettings.includeComments = true
            _ = try? await self.syncCoordinator.archiveSingleStory(story, settings: interactiveSettings) { stage in
                await MainActor.run {
                    self.stageAnimator.reportStage(stage, for: storyID)
                }
            }
            await MainActor.run {
                self.inFlightStoryTasks.removeValue(forKey: storyID)
                self.stageAnimator.reportCompleted(for: storyID)
                self.notifyLibraryChanged()
                self.scheduleWidgetReload()
            }
        }
    }

    /// Immediately downloads, extracts, sanitizes, and processes a single story + comments + companion links.
    /// Does not re-download already-saved stories unless `force` is true (e.g. explicit context menu action).
    func archiveStoryImmediately(_ story: Story, force: Bool = false) async {
        ensureStoryDownloadStarted(story, force: force)
        if let task = inFlightStoryTasks[story.id] {
            await task.value
        }
    }

    func runFlightPackDownload(
        interactive: Bool = false,
        storyCountOverride: Int? = nil,
        downloadOnly: Bool = false,
        managedBySystemBackgroundTask: Bool = false,
        onSystemProgress: (@Sendable (SyncProgress) -> Void)?
    ) async {
        var effectiveSettings = downloadSettings
        if let storyCountOverride {
            effectiveSettings.storiesPerSync = storyCountOverride
        }
        if interactive {
            effectiveSettings.feedsToSync = [activeFeed]
            effectiveSettings.wifiOnly = false
            effectiveSettings.respectLowDataMode = false
            effectiveSettings.respectLowPowerMode = false
        }

        let usesAI = downloadSettings.enableOnDeviceIntelligenceCleaning && intelligenceAvailability.isAvailable
        var didDownloadAny = false
        var pausedAwaitingForeground = false
        var awaitingCount = 0

        let syncedCount = (try? await syncCoordinator.syncTopStories(
            settings: effectiveSettings,
            downloadOnly: downloadOnly,
            canContinueProcessing: {
                await MainActor.run { UIApplication.shared.applicationState == .active }
            }
        ) { progress in
            if !progress.isStoryStageTickOnly {
                onSystemProgress?(progress)
            }
            if progress.phase == .downloadedAwaitingForeground {
                await MainActor.run {
                    pausedAwaitingForeground = true
                    awaitingCount = max(1, progress.total - (progress.completed < progress.total ? progress.completed : 0))
                }
            }
            // When iOS 26 BGContinuedProcessingTask owns the Lock Screen card during Phase 1 downloads,
            // don't launch a second competing ActivityKit Live Activity on the Lock Screen.
            let shouldUseCustomLiveActivity = !managedBySystemBackgroundTask
            if shouldUseCustomLiveActivity && !progress.isStoryStageTickOnly && progress.phase != .complete && progress.total > 0 {
                await MainActor.run {
                    didDownloadAny = true
                    if self.activeFlightPackActivity == nil {
                        self.startFlightPackActivity(totalStories: progress.total, usesAI: usesAI)
                    }
                }
            } else if !progress.isStoryStageTickOnly && progress.phase != .complete && progress.total > 0 {
                await MainActor.run { didDownloadAny = true }
            }
            await MainActor.run { self.applySyncProgress(progress) }
            if shouldUseCustomLiveActivity && !progress.isStoryStageTickOnly,
               await MainActor.run(body: { self.activeFlightPackActivity != nil }) {
                await self.updateFlightPackActivity(progress: progress)
            }
        }) ?? 0

        try? await repository.repairStaleDownloadingStatuses(fileStore: fileStore)
        if activeFlightPackActivity != nil {
            if pausedAwaitingForeground {
                await finishFlightPackActivityAwaitingForeground(remainingCount: awaitingCount, usesAI: usesAI)
            } else {
                await finishFlightPackActivity(syncedCount: syncedCount, usesAI: usesAI)
            }
        }
        activeFlightPackTask = nil
        activeSyncProgress = nil
        if didDownloadAny {
            if pausedAwaitingForeground {
                stageAnimator.resetAll()
            } else {
                for storyID in stageAnimator.activeStoryIDs {
                    stageAnimator.reportCompleted(for: storyID)
                }
            }
        } else if interactive {
            stageAnimator.finishBulkAlreadyUpToDate()
        }
        notifyLibraryChanged()
        if syncedCount > 0 {
            scheduleWidgetReload()
        }
    }
}
