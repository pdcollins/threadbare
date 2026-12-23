@preconcurrency import ActivityKit
import ArticleArchiver
import AudioReader
import BackgroundTasks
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
    public var libraryRevision: Int = 0
    private var activeFlightPackActivity: Activity<FlightPackActivityAttributes>?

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

    /// Triggers a user-initiated "Flight Pack" download using iOS 26+ `BGContinuedProcessingTask`
    /// when available, falling back to an in-app Live Activity task (e.g., on Simulator).
    public func triggerFlightPackDownload() {
        guard activeSyncProgress == nil else { return }

        if #available(iOS 26.0, *) {
            do {
                try backgroundSync.submitFlightPackTask(
                    title: "Downloading Top \(downloadSettings.storiesPerSync) HN Stories"
                )
                return
            } catch {
                // Simulator or restricted environments fall back cleanly to foreground + Live Activity
            }
        }

        Task {
            await runFlightPackDownload(onSystemProgress: nil)
        }
    }

    public func runFlightPackDownload(
        onSystemProgress: (@Sendable (SyncProgress) -> Void)?
    ) async {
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
            onSystemProgress?(progress)
            await MainActor.run {
                self.activeSyncProgress = progress.completed >= progress.total ? nil : progress
            }
            await self.updateFlightPackActivity(progress: progress)
        }

        await activeFlightPackActivity?.end(nil, dismissalPolicy: .default)
        activeFlightPackActivity = nil
        activeSyncProgress = nil
        notifyLibraryChanged()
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
        notifyLibraryChanged()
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
