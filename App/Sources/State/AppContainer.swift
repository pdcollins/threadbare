@preconcurrency import ActivityKit
import ArticleArchiver
import AudioReader
import Foundation
import HNCore
import Observation
import OfflineStorage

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
    public var lastCloudSyncDate: Date?
    private var activeFlightPackActivity: Activity<FlightPackActivityAttributes>?

    public init() {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.example.offlinehn"
        let appGroupID = "group.\(bundleID)"
        let baseDir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]

        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        let dbURL = baseDir.appendingPathComponent("offlinehn.sqlite")

        self.database = try! DatabaseManager(databaseURL: dbURL)
        self.fileStore = try! ArchiveFileStore(baseDirectory: baseDir)
        self.repository = StoryRepository(database: database)
        self.firebase = FirebaseHNClient()
        self.algolia = AlgoliaHNClient()
        self.archiver = ArticleArchiver(fileStore: fileStore)
        self.syncCoordinator = OfflineSyncCoordinator(
            firebase: firebase,
            algolia: algolia,
            archiver: archiver,
            repository: repository,
            fileStore: fileStore,
            database: database,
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

        if let data = UserDefaults.standard.data(forKey: "downloadSettings"),
           let decoded = try? JSONDecoder().decode(DownloadSettings.self, from: data) {
            self.downloadSettings = decoded
        } else {
            self.downloadSettings = DownloadSettings()
        }

        if let data = UserDefaults.standard.data(forKey: "readerTypography"),
           let decoded = try? JSONDecoder().decode(ReaderTypographySettings.self, from: data) {
            self.typography = decoded
        } else {
            self.typography = ReaderTypographySettings()
        }
    }

    public func triggerFlightPackDownload() {
        Task {
            let initialState = FlightPackActivityAttributes.ContentState(
                completedStories: 0,
                totalStories: downloadSettings.storiesPerSync,
                currentTitle: "Starting download..."
            )
            activeFlightPackActivity = try? Activity.request(
                attributes: FlightPackActivityAttributes(),
                content: .init(state: initialState, staleDate: nil)
            )

            _ = try? await syncCoordinator.syncTopStories(settings: downloadSettings) { progress in
                await MainActor.run {
                    self.activeSyncProgress = progress.completed >= progress.total ? nil : progress
                }
                await self.updateFlightPackActivity(progress: progress)
            }

            await activeFlightPackActivity?.end(nil, dismissalPolicy: .default)
            activeFlightPackActivity = nil
        }
    }

    private func updateFlightPackActivity(progress: SyncProgress) async {
        let updated = FlightPackActivityAttributes.ContentState(
            completedStories: progress.completed,
            totalStories: max(1, progress.total),
            currentTitle: progress.currentTitle
        )
        await activeFlightPackActivity?.update(.init(state: updated, staleDate: nil))
    }

    /// Two-way opt-in CloudKit Private DB merge (fetch remote -> merge locally -> push combined).
    public func syncWithPrivateCloud() async throws {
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
    }

    public func restoreJSONBackup(from url: URL) async throws {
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
