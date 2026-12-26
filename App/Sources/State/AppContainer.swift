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
            let cadenceChanged = oldValue.cadence != downloadSettings.cadence
            let chargingChanged = oldValue.chargingOnly != downloadSettings.chargingOnly
            persistDownloadSettings(cadenceChanged: cadenceChanged, chargingChanged: chargingChanged)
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
    public var lastCloudSyncDate: Date? {
        didSet {
            if let lastCloudSyncDate {
                UserDefaults.standard.set(lastCloudSyncDate.timeIntervalSince1970, forKey: "threadbare.lastCloudSyncDate")
            } else {
                UserDefaults.standard.removeObject(forKey: "threadbare.lastCloudSyncDate")
            }
        }
    }
    public var libraryRevision: Int = 0
    public var backgroundSyncStatus: BackgroundSyncStatus = BackgroundSyncStatus()
    private var didWarmUpBackgroundAssets = false
    var activeFlightPackActivity: Activity<FlightPackActivityAttributes>?
    var lastActivityKey: String = ""
    var lastActivityPhaseRank: Int = -1
    var lastActivityCompleted: Int = 0
    var lastActivityUpdateDate: Date = .distantPast
    var activeFlightPackTask: Task<Void, Never>?
    var activeResumeProcessingTask: Task<Void, Never>?
    var activeFlightPackRunID: UUID?
    var activeBatchTrackedStoryIDs: Set<Int> = []
    var pendingFlightPackToken: UUID?
    var pendingFlightPackCountOverride: Int?
    var inFlightStoryTasks: [Int: Task<Void, Never>] = [:]
    var libraryNotifyDebounceTask: Task<Void, Never>?
    var settingsPersistWorkItem: DispatchWorkItem?
    var predictivePrefetchTask: Task<Void, Never>?
    var autoCloudSyncTask: Task<Void, Never>?
    let cloudSyncCoalescer = CloudSyncCoalescer()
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
            },
            onBatchArchived: { entries in
                try? await SpotlightIndexer.indexBatch(entries)
            },
            onDeferredUpgradeComplete: nil
        )
        let loadedDownloadSettings = Self.loadDecoded(DownloadSettings.self, key: "downloadSettings") ?? DownloadSettings()
        self.backgroundSync = BackgroundSyncManager(bundleIdentifier: bundleID, initialSettings: loadedDownloadSettings)
        let iCloudFlag = UserDefaults.standard.bool(forKey: "iCloudSyncEnabled")
        self.iCloudSyncEnabled = iCloudFlag
        self.cloudSync = PrivateCloudSyncManager(
            containerIdentifier: "iCloud.\(bundleID)",
            isEnabled: iCloudFlag
        )
        self.audioReader = AudioReaderController()
        let savedCloudTimestamp = UserDefaults.standard.double(forKey: "threadbare.lastCloudSyncDate")
        self.lastCloudSyncDate = savedCloudTimestamp > 0 ? Date(timeIntervalSince1970: savedCloudTimestamp) : nil
        self.downloadSettings = loadedDownloadSettings
        self.backgroundSyncStatus = backgroundSync.loadStatus()
        self.typography = Self.loadDecoded(ReaderTypographySettings.self, key: "readerTypography") ?? ReaderTypographySettings()
        startServices()
    }

    public var processingSymbolName: String {
        let useAI = downloadSettings.enableOnDeviceIntelligenceCleaning && intelligenceAvailability.isAvailable
        return useAI ? "sparkles" : "doc.plaintext"
    }

    public func refreshIntelligenceAvailabilityIfNeeded() {
        Self.queryIntelligenceAvailabilityOffMain { [weak self] availability in
            Task { @MainActor [weak self] in
                self?.intelligenceAvailability = availability
            }
        }
    }

    /// Schedules background refresh/archive tasks off the main thread without clobbering
    /// already-pending compatible `BGTaskRequest`s unless forced by a cadence/power change.
    public func scheduleBackgroundTasksAsync(
        forceRefresh: Bool = false,
        forceProcessing: Bool = false,
        reason: BackgroundScheduleReason = .ensureScheduled
    ) {
        Self.dispatchBackgroundTaskScheduling(
            settings: downloadSettings,
            bgSync: backgroundSync,
            forceRefresh: forceRefresh,
            forceProcessing: forceProcessing,
            reason: reason
        )
    }

    public func refreshBackgroundSyncStatus() {
        backgroundSyncStatus = backgroundSync.loadStatus()
    }

    public func warmUpBackgroundAssetsIfNeeded() {
        guard !didWarmUpBackgroundAssets, UIApplication.shared.applicationState != .background else { return }
        didWarmUpBackgroundAssets = true
        warmUpBackgroundAssets()
    }

    public func notifyLibraryChanged() {
        libraryNotifyDebounceTask?.cancel()
        libraryRevision += 1
    }

    /// Coalesces rapid per-story completion ticks during bulk sync so the feed list never reloads
    /// repeatedly while scrolling.
    public func scheduleLibraryRefresh() {
        libraryNotifyDebounceTask?.cancel()
        let delayMs = activeSyncProgress != nil ? 380 : 220
        libraryNotifyDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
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

    public func markSyncedSettingsModified() {
        UserDefaults.standard.set(Date.now.timeIntervalSince1970, forKey: "threadbare.syncedSettingsUpdatedAt")
        scheduleAutoCloudSync(delaySeconds: 2.5)
    }

    public var localSyncedSettingsUpdatedAt: Date {
        let timestamp = UserDefaults.standard.double(forKey: "threadbare.syncedSettingsUpdatedAt")
        return timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : .distantPast
    }

    public var localReadStateResetAt: Date? {
        let timestamp = UserDefaults.standard.double(forKey: "threadbare.readStateResetAt")
        return timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil
    }

    public func recordLocalReadStateReset() {
        UserDefaults.standard.set(Date.now.timeIntervalSince1970, forKey: "threadbare.readStateResetAt")
    }
}

private extension AppContainer {
    func startServices() {
        stageAnimator.setCompletionHandler { [weak self] in
            self?.scheduleLibraryRefresh()
        }
        let coordinator = syncCoordinator
        Task { [weak self] in
            await coordinator.setOnDeferredUpgradeComplete { [weak self] in
                await MainActor.run { self?.scheduleLibraryRefresh() }
            }
        }
        startNetworkMonitor()
        refreshIntelligenceAvailabilityIfNeeded()
        warmUpBackgroundAssetsIfNeeded()
    }

    func warmUpBackgroundAssets() {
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

    func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.isOnline = online
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.threadbare.networkmonitor", qos: .utility))
    }

    static func loadDecoded<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func openStorage(preferredDirectory: URL) -> (DatabaseManager, ArchiveFileStore) {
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

    static func migrateLegacyDatabaseIfNeeded(in directory: URL, destination: URL) {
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

    func persistDownloadSettings(cadenceChanged: Bool, chargingChanged: Bool) {
        settingsPersistWorkItem?.cancel()
        let work = Self.makeSettingsPersistWorkItem(
            settings: downloadSettings,
            bgSync: backgroundSync,
            cadenceChanged: cadenceChanged,
            chargingChanged: chargingChanged
        )
        settingsPersistWorkItem = work
        Self.systemWorkQueue.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    /// Created in a `nonisolated` context so Swift 6 never attaches a `@MainActor` executor
    /// assertion to closures dispatched onto `systemWorkQueue`.
    nonisolated static func makeSettingsPersistWorkItem(
        settings: DownloadSettings,
        bgSync: BackgroundSyncManager,
        cadenceChanged: Bool,
        chargingChanged: Bool
    ) -> DispatchWorkItem {
        DispatchWorkItem {
            if let data = try? JSONEncoder().encode(settings) {
                UserDefaults.standard.set(data, forKey: "downloadSettings")
            }
            bgSync.updateCachedSettings(settings)
            if cadenceChanged || chargingChanged {
                bgSync.scheduleBackgroundTasks(
                    settings: settings,
                    forceRefresh: cadenceChanged,
                    forceProcessing: cadenceChanged || chargingChanged,
                    reason: .cadenceChanged
                )
            }
        }
    }

    nonisolated static func queryIntelligenceAvailabilityOffMain(
        completion: @escaping @Sendable (IntelligenceAvailability) -> Void
    ) {
        systemWorkQueue.async {
            completion(ArticleIntelligenceCleaner.availability)
        }
    }

    nonisolated static func dispatchBackgroundTaskScheduling(
        settings: DownloadSettings,
        bgSync: BackgroundSyncManager,
        forceRefresh: Bool,
        forceProcessing: Bool,
        reason: BackgroundScheduleReason
    ) {
        systemWorkQueue.async {
            bgSync.scheduleBackgroundTasks(
                settings: settings,
                forceRefresh: forceRefresh,
                forceProcessing: forceProcessing,
                reason: reason
            )
        }
    }

    func persistTypography() {
        if let data = try? JSONEncoder().encode(typography) {
            UserDefaults.standard.set(data, forKey: "readerTypography")
        }
    }
}
