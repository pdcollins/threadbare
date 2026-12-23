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
    public let nonce: UUID

    public init(storyID: Int, openComments: Bool, nonce: UUID = UUID()) {
        self.storyID = storyID
        self.openComments = openComments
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
        didSet { persistDownloadSettings() }
    }
    public var typography: ReaderTypographySettings {
        didSet { persistTypography() }
    }
    public var iCloudSyncEnabled: Bool {
        didSet {
            UserDefaults.standard.set(iCloudSyncEnabled, forKey: "iCloudSyncEnabled")
            Task { await cloudSync.setEnabled(iCloudSyncEnabled) }
        }
    }

    public var activeSyncProgress: SyncProgress?
    public let stageAnimator = StoryStageAnimator()
    public var activeFeed: FeedType = .top
    public var isOnline: Bool = true
    public var cachedFeedStories: [FeedType: [Story]] = [:]
    public var loadedFeedsInSession: Set<FeedType> = []
    public var pendingNavigationTarget: StoryNavigationTarget?
    public var lastCloudSyncDate: Date?
    public var libraryRevision: Int = 0
    private var activeFlightPackActivity: Activity<FlightPackActivityAttributes>?
    private var lastActivityKey: String = ""
    private var activeFlightPackTask: Task<Void, Never>?
    private var libraryNotifyDebounceTask: Task<Void, Never>?
    var predictivePrefetchTask: Task<Void, Never>?
    private let pathMonitor = NWPathMonitor()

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
            self?.scheduleLibraryRefresh()
        }
        startNetworkMonitor()
        warmUpBackgroundAssets()
    }

    private func warmUpBackgroundAssets() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            // Pre-warm haptic engine so the first context menu long-press never stalls XPC / audio.
            UIImpactFeedbackGenerator(style: .medium).prepare()
            UISelectionFeedbackGenerator().prepare()
            self?.audioReader.warmUpInBackground()
        }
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
        let useAI = downloadSettings.enableOnDeviceIntelligenceCleaning && ArticleIntelligenceCleaner.availability.isAvailable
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

    public func navigateToStory(id storyID: Int, openComments: Bool) {
        pendingNavigationTarget = StoryNavigationTarget(storyID: storyID, openComments: openComments)
    }

    /// Immediately starts downloading, sanitizing, and processing Top N stories while the app is open
    /// (works on cellular regardless of background Wi-Fi Only preference).
    public func triggerFlightPackDownload(count: Int? = nil) {
        guard activeSyncProgress == nil && stageAnimator.bulkStage == nil else { return }
        predictivePrefetchTask?.cancel()
        predictivePrefetchTask = nil
        let targetCount = count ?? downloadSettings.storiesPerSync
        activeSyncProgress = SyncProgress(
            phase: .downloading,
            completed: 0,
            total: targetCount,
            currentTitle: "Fetching top \(targetCount) stories..."
        )
        stageAnimator.reportStage(.downloading(progress: 0.12), for: StoryStageAnimator.bulkTrackID)

        activeFlightPackTask = Task.detached(priority: .utility) { [weak self] in
            await self?.runFlightPackDownload(interactive: true, storyCountOverride: targetCount, onSystemProgress: nil)
        }
    }

    public func cancelFlightPackDownload() {
        activeFlightPackTask?.cancel()
        activeFlightPackTask = nil
        activeSyncProgress = nil
        stageAnimator.resetAll()
        Task {
            try? await repository.resetStaleDownloadingStatuses()
            await activeFlightPackActivity?.end(nil, dismissalPolicy: .immediate)
            activeFlightPackActivity = nil
            notifyLibraryChanged()
        }
    }

    /// Immediately downloads, extracts, sanitizes, and processes a single story + comments + companion links.
    /// Does not re-download already-cached stories unless `force` is true (e.g. explicit context menu action).
    public func archiveStoryImmediately(_ story: Story, force: Bool = false) async {
        if !force && story.offlineStatus.isAvailableOffline { return }
        guard stageAnimator.currentStage(for: story.id) == nil else { return }
        stageAnimator.reportStage(.downloading(progress: 0.20), for: story.id)
        defer {
            stageAnimator.reportCompleted(for: story.id)
            scheduleLibraryRefresh()
        }

        var interactiveSettings = downloadSettings
        interactiveSettings.wifiOnly = false
        interactiveSettings.respectLowDataMode = false
        interactiveSettings.includeComments = true
        _ = try? await syncCoordinator.archiveSingleStory(story, settings: interactiveSettings) { stage in
            await MainActor.run {
                self.stageAnimator.reportStage(stage, for: story.id)
            }
        }
    }

    public func runFlightPackDownload(
        interactive: Bool = false,
        storyCountOverride: Int? = nil,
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

        let usesAI = downloadSettings.enableOnDeviceIntelligenceCleaning && ArticleIntelligenceCleaner.availability.isAvailable
        startFlightPackActivity(totalStories: effectiveSettings.storiesPerSync, usesAI: usesAI)

        let syncedCount = (try? await syncCoordinator.syncTopStories(settings: effectiveSettings) { progress in
            onSystemProgress?(progress)
            await MainActor.run { self.applySyncProgress(progress) }
            await self.updateFlightPackActivity(progress: progress)
        }) ?? 0

        try? await repository.resetStaleDownloadingStatuses()
        await finishFlightPackActivity(syncedCount: syncedCount, usesAI: usesAI)
        activeFlightPackTask = nil
        activeSyncProgress = nil
        for storyID in stageAnimator.activeStoryIDs {
            stageAnimator.reportCompleted(for: storyID)
        }
        notifyLibraryChanged()
    }

    private func persistDownloadSettings() {
        if let data = try? JSONEncoder().encode(downloadSettings) {
            UserDefaults.standard.set(data, forKey: "downloadSettings")
        }
        backgroundSync.scheduleBackgroundTasks(settings: downloadSettings)
    }

    private func persistTypography() {
        if let data = try? JSONEncoder().encode(typography) {
            UserDefaults.standard.set(data, forKey: "readerTypography")
        }
    }
}

private extension AppContainer {
    func startFlightPackActivity(totalStories: Int, usesAI: Bool) {
        let initialState = FlightPackActivityAttributes.ContentState(
            phase: .downloading, completedStories: 0, totalStories: totalStories,
            currentTitle: "Fetching top \(totalStories) stories...", usesIntelligence: usesAI
        )
        lastActivityKey = ""
        activeFlightPackActivity = try? Activity.request(
            attributes: FlightPackActivityAttributes(),
            content: .init(state: initialState, staleDate: nil)
        )
    }

    func finishFlightPackActivity(syncedCount: Int, usesAI: Bool) async {
        let finalSummary = syncedCount > 0
            ? "\(syncedCount) \(syncedCount == 1 ? "article" : "articles") & comments ready offline"
            : "All top articles are already cached offline"
        let finalState = FlightPackActivityAttributes.ContentState(
            phase: .complete, completedStories: max(1, syncedCount), totalStories: max(1, syncedCount),
            currentTitle: finalSummary, usesIntelligence: usesAI
        )
        await activeFlightPackActivity?.end(
            .init(state: finalState, staleDate: nil),
            dismissalPolicy: .after(.now.addingTimeInterval(15))
        )
        activeFlightPackActivity = nil
    }

    func updateFlightPackActivity(progress: SyncProgress) async {
        let key = "\(progress.phase.rawValue):\(progress.completed):\(progress.total)"
        guard key != lastActivityKey else { return }
        lastActivityKey = key

        let activityPhase: FlightPackActivityPhase
        let subtitle: String
        switch progress.phase {
        case .downloading:
            activityPhase = .downloading
            subtitle = progress.currentTitle
        case .processing:
            activityPhase = .processing
            subtitle = progress.currentTitle
        case .complete:
            activityPhase = .complete
            subtitle = progress.total > 0
                ? "\(progress.total) \(progress.total == 1 ? "article" : "articles") & comments ready offline"
                : "All top articles are already cached offline"
        }

        let usesAI = downloadSettings.enableOnDeviceIntelligenceCleaning && ArticleIntelligenceCleaner.availability.isAvailable
        let updated = FlightPackActivityAttributes.ContentState(
            phase: activityPhase,
            completedStories: progress.completed,
            totalStories: max(1, progress.total),
            currentTitle: subtitle,
            usesIntelligence: usesAI
        )
        await activeFlightPackActivity?.update(.init(state: updated, staleDate: nil))
    }

    func applySyncProgress(_ progress: SyncProgress) {
        if progress.phase == .complete {
            activeSyncProgress = nil
            if progress.total == 0 {
                stageAnimator.resetAll()
            } else {
                for storyID in stageAnimator.activeStoryIDs {
                    stageAnimator.reportCompleted(for: storyID)
                }
            }
            scheduleLibraryRefresh()
            return
        }

        if let queuedIDs = progress.queuedStoryIDs {
            for storyID in queuedIDs where stageAnimator.currentStage(for: storyID) == nil {
                stageAnimator.reportStage(.downloading(progress: 0.18), for: storyID)
            }
            return
        }

        if let sid = progress.storyID {
            if let stage = progress.storyStage {
                stageAnimator.reportStage(stage, for: sid)
            } else {
                stageAnimator.reportCompleted(for: sid)
                scheduleLibraryRefresh()
            }
        }

        let isNewPhase = activeSyncProgress?.phase != progress.phase
        let isAdvancing = progress.completed >= (activeSyncProgress?.completed ?? 0)
        if isNewPhase || isAdvancing {
            activeSyncProgress = progress
            let fraction = Double(progress.completed) / Double(max(1, progress.total))
            if progress.phase == .processing {
                stageAnimator.reportStage(.processing(progress: max(0.12, fraction)), for: StoryStageAnimator.bulkTrackID)
            } else {
                stageAnimator.reportStage(.downloading(progress: max(0.12, fraction)), for: StoryStageAnimator.bulkTrackID)
            }
        }
    }
}
