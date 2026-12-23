@preconcurrency import ActivityKit
import ArticleArchiver
import AudioReader
import BackgroundTasks
import Foundation
import HNCore
import Observation
import OfflineStorage
import UIKit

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
    public var storySyncStages: [Int: StorySyncStage] { stageAnimator.displayedStages }
    public var activeFeed: FeedType = .top
    public var lastCloudSyncDate: Date?
    public var libraryRevision: Int = 0
    private var activeFlightPackActivity: Activity<FlightPackActivityAttributes>?
    private var activeFlightPackTask: Task<Void, Never>?
    var predictivePrefetchTask: Task<Void, Never>?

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

    public func notifyLibraryChanged() {
        libraryRevision += 1
    }

    /// Immediately starts downloading, sanitizing, and processing Top N stories while the app is open
    /// (works on cellular regardless of background Wi-Fi Only preference).
    public func triggerFlightPackDownload(count: Int? = nil) {
        guard activeSyncProgress == nil else { return }
        predictivePrefetchTask?.cancel()
        predictivePrefetchTask = nil
        let targetCount = count ?? downloadSettings.storiesPerSync
        activeSyncProgress = SyncProgress(
            phase: .downloading,
            completed: 0,
            total: targetCount,
            currentTitle: "Fetching top \(targetCount) stories..."
        )

        activeFlightPackTask = Task { [weak self] in
            let bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "ThreadbareBulkDownload") { [weak self] in
                Task { @MainActor in self?.cancelFlightPackDownload() }
            }
            defer {
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                }
            }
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
        guard storySyncStages[story.id] == nil else { return }
        stageAnimator.reportStage(.downloading(progress: 0.20), for: story.id)
        defer {
            stageAnimator.reportCompleted(for: story.id)
            notifyLibraryChanged()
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
            effectiveSettings.wifiOnly = false
            effectiveSettings.respectLowDataMode = false
        }

        let initialState = FlightPackActivityAttributes.ContentState(
            completedStories: 0,
            totalStories: effectiveSettings.storiesPerSync,
            currentTitle: "Downloading top \(effectiveSettings.storiesPerSync) stories..."
        )
        activeFlightPackActivity = try? Activity.request(
            attributes: FlightPackActivityAttributes(),
            content: .init(state: initialState, staleDate: nil)
        )

        _ = try? await syncCoordinator.syncTopStories(settings: effectiveSettings) { progress in
            onSystemProgress?(progress)
            await MainActor.run {
                self.applySyncProgress(progress)
            }
            await self.updateFlightPackActivity(progress: progress)
        }

        try? await repository.resetStaleDownloadingStatuses()
        await activeFlightPackActivity?.end(nil, dismissalPolicy: .default)
        activeFlightPackActivity = nil
        activeFlightPackTask = nil
        activeSyncProgress = nil
        notifyLibraryChanged()
    }

    private func applySyncProgress(_ progress: SyncProgress) {
        if progress.phase == .complete {
            activeSyncProgress = nil
            for storyID in Array(stageAnimator.displayedStages.keys) {
                stageAnimator.reportCompleted(for: storyID)
            }
            notifyLibraryChanged()
            return
        }

        if let queuedIDs = progress.queuedStoryIDs {
            for storyID in queuedIDs where storySyncStages[storyID] == nil {
                stageAnimator.reportStage(.downloading(progress: 0.18), for: storyID)
            }
        }

        if let sid = progress.storyID {
            if let stage = progress.storyStage {
                stageAnimator.reportStage(stage, for: sid)
            } else {
                stageAnimator.reportCompleted(for: sid)
                notifyLibraryChanged()
            }
        }

        let isNewPhase = activeSyncProgress?.phase != progress.phase
        let isAdvancing = progress.completed >= (activeSyncProgress?.completed ?? 0)
        if isNewPhase || isAdvancing {
            activeSyncProgress = progress
        }
    }

    private func updateFlightPackActivity(progress: SyncProgress) async {
        let label = "\(progress.phase.label): \(progress.currentTitle)"
        let updated = FlightPackActivityAttributes.ContentState(
            completedStories: progress.completed,
            totalStories: max(1, progress.total),
            currentTitle: label
        )
        await activeFlightPackActivity?.update(.init(state: updated, staleDate: nil))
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

public extension AppContainer {
    /// Predictively queues the next uncached unread story (e.g. #11 when reading #1 of Top 10)
    /// whenever the user is actively reading and no other downloads are running.
    func schedulePredictivePrefetch(afterReading story: Story) {
        guard downloadSettings.enablePredictivePrefetch,
              activeSyncProgress == nil,
              storySyncStages.isEmpty else { return }

        predictivePrefetchTask?.cancel()
        let feed = activeFeed
        predictivePrefetchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1_200))
            guard !Task.isCancelled, let self else { return }
            guard self.activeSyncProgress == nil, self.storySyncStages.isEmpty else { return }

            let settings = self.downloadSettings
            guard let nextStory = await self.syncCoordinator.nextPredictiveStoryToPrefetch(
                in: feed,
                settings: settings
            ) else { return }
            guard !Task.isCancelled, self.activeSyncProgress == nil, self.storySyncStages[nextStory.id] == nil else {
                return
            }

            self.stageAnimator.reportStage(.downloading(progress: 0.25), for: nextStory.id)
            defer {
                self.stageAnimator.reportCompleted(for: nextStory.id)
                self.notifyLibraryChanged()
            }
            _ = try? await self.syncCoordinator.archiveSingleStory(nextStory, settings: settings) { stage in
                await MainActor.run {
                    self.stageAnimator.reportStage(stage, for: nextStory.id)
                }
            }
        }
    }

    /// Runs on-device Apple Intelligence processing on an already-cached article 100% offline.
    func polishCachedArticleOffline(storyID: Int) async -> ArchivedArticle? {
        guard let existing = try? await repository.fetchArchive(storyID: storyID),
              let polished = try? await archiver.enhanceCachedArchiveOffline(
                  existing,
                  filterImages: downloadSettings.enableIntelligenceImageFiltering
              ) else {
            return nil
        }
        try? await repository.saveArchive(polished, status: .readerCached)
        notifyLibraryChanged()
        return polished
    }

    /// Runs scheduled background archive sync while publishing live per-story stages to the UI if foregrounded.
    func runBackgroundArchiveSync() async {
        guard activeSyncProgress == nil else { return }
        await runFlightPackDownload(interactive: false, onSystemProgress: nil)
    }

    /// Finishes offline processing for any previously downloaded `raw_manifest.json` payloads on disk.
    func resumePendingOfflineProcessing() async {
        guard activeSyncProgress == nil else { return }
        try? await repository.resetStaleDownloadingStatuses()
        let processed = await syncCoordinator.processAllPendingStagedOffline(settings: downloadSettings)
        if processed > 0 {
            notifyLibraryChanged()
        }
    }

    /// Two-way opt-in CloudKit Private DB merge (fetch remote -> merge locally -> push combined).
    func syncWithPrivateCloud() async throws {
        guard iCloudSyncEnabled else { return }
        if let remote = try await cloudSync.fetchMetadataSnapshot() {
            try await repository.applyRestoredMetadata(
                bookmarkedStoryIDs: remote.bookmarkedIDs,
                readStoryIDs: remote.readStoryIDs,
                highlights: remote.highlights
            )
            for domain in remote.mutedDomains where !downloadSettings.mutedDomains.contains(domain) {
                downloadSettings.mutedDomains.append(domain)
            }
        }
        let localBundle = try await repository.buildBackupBundle(mutedDomains: downloadSettings.mutedDomains)
        try await cloudSync.pushMetadata(
            bookmarkedIDs: localBundle.bookmarkedStoryIDs,
            readStoryIDs: localBundle.readStoryIDs,
            highlights: localBundle.highlights,
            mutedDomains: localBundle.mutedDomains
        )
        lastCloudSyncDate = .now
        notifyLibraryChanged()
    }

    func restoreJSONBackup(from url: URL) async throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let bundle = try await cloudSync.importJSONBackup(from: data)
        try await repository.applyRestoredMetadata(
            bookmarkedStoryIDs: bundle.bookmarkedStoryIDs,
            readStoryIDs: bundle.readStoryIDs,
            highlights: bundle.highlights
        )
        for domain in bundle.mutedDomains where !downloadSettings.mutedDomains.contains(domain) {
            downloadSettings.mutedDomains.append(domain)
        }
        notifyLibraryChanged()
    }
}
