import Foundation
import HNCore
import Network
import OfflineStorage

public enum SyncPhase: String, Sendable {
    case downloading
    case processing
    case complete

    public var label: String {
        switch self {
        case .downloading: "Downloading"
        case .processing: "Processing offline"
        case .complete: "Complete"
        }
    }
}

public struct SyncProgress: Sendable {
    public let phase: SyncPhase
    public let completed: Int
    public let total: Int
    public let currentTitle: String
    public let storyID: Int?
    public let storyProgress: Double?

    public init(
        phase: SyncPhase = .downloading,
        completed: Int,
        total: Int,
        currentTitle: String,
        storyID: Int? = nil,
        storyProgress: Double? = nil
    ) {
        self.phase = phase
        self.completed = completed
        self.total = total
        self.currentTitle = currentTitle
        self.storyID = storyID
        self.storyProgress = storyProgress
    }
}

/// End-to-end offline sync engine connecting Firebase + Algolia + ArticleArchiver + GRDB + LRU Storage.
/// Bulk syncs run in TWO phases so signal loss (e.g. boarding a flight) never blocks downloads behind AI/Readability:
/// - **Phase 1 (Network First):** Concurrently downloads ALL raw HTML/PDF, full-res images, comments, and up to 5
///   companion links per story straight to disk.
/// - **Phase 2 (100% Offline Processing):** Runs Readability.js, sanitization, and on-device Apple Intelligence
///   strictly from disk with zero network dependency.
public actor OfflineSyncCoordinator {
    let firebase: FirebaseHNClient
    let algolia: AlgoliaHNClient
    let archiver: ArticleArchiver
    let repository: StoryRepository
    let fileStore: ArchiveFileStore
    let database: DatabaseManager
    let onStoryArchived: (@Sendable (Story, ArchivedArticle) async -> Void)?

    public init(
        firebase: FirebaseHNClient,
        algolia: AlgoliaHNClient,
        archiver: ArticleArchiver,
        repository: StoryRepository,
        fileStore: ArchiveFileStore,
        database: DatabaseManager,
        onStoryArchived: (@Sendable (Story, ArchivedArticle) async -> Void)? = nil
    ) {
        self.firebase = firebase
        self.algolia = algolia
        self.archiver = archiver
        self.repository = repository
        self.fileStore = fileStore
        self.database = database
        self.onStoryArchived = onStoryArchived
    }

    public func refreshFeed(
        _ feed: FeedType,
        limit: Int = 50,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsConstrainedNetworkAccess: Bool = true
    ) async throws -> [Story] {
        let ids = try await firebase.fetchStoryIDs(
            for: feed,
            limit: limit,
            allowsExpensiveNetworkAccess: allowsExpensiveNetworkAccess,
            allowsConstrainedNetworkAccess: allowsConstrainedNetworkAccess
        )
        let stories = try await firebase.fetchStories(
            ids: ids,
            feed: feed,
            allowsExpensiveNetworkAccess: allowsExpensiveNetworkAccess,
            allowsConstrainedNetworkAccess: allowsConstrainedNetworkAccess
        )
        try await repository.upsertStories(stories, for: feed)
        return try await repository.fetchStories(feed: feed, limit: limit)
    }

    /// Processes a single story immediately from disk if it was already staged during Phase 1 (100% offline!).
    public func processStagedStoryIfPresent(_ story: Story, settings: DownloadSettings) async -> OfflineStatus? {
        guard await archiver.hasStagedRawPayload(storyID: story.id) else { return nil }
        guard let (archive, status) = try? await archiver.processStagedArticleOffline(
            storyID: story.id,
            settings: settings,
            allowOnlineWebArchive: false
        ), let archive else {
            return nil
        }
        try? await repository.saveArchive(archive, status: status)
        await onStoryArchived?(story, archive)
        return status
    }

    /// Finishes processing any leftover `raw_manifest.json` files on disk (e.g. if app relaunched in Airplane Mode).
    @discardableResult
    public func processAllPendingStagedOffline(settings: DownloadSettings) async -> Int {
        let stagedIDs = await fileStore.listStagedStoryIDs()
        guard !stagedIDs.isEmpty else { return 0 }

        var finished = 0
        for storyID in stagedIDs {
            if Task.isCancelled { break }
            guard let manifest = await archiver.loadStagedManifest(storyID: storyID),
                  let (archive, status) = try? await archiver.processStagedArticleOffline(
                      storyID: storyID,
                      settings: settings,
                      allowOnlineWebArchive: false
                  ), let archive else {
                continue
            }
            if let story = try? await repository.fetchStory(id: storyID) {
                try? await repository.saveArchive(archive, status: status)
                await onStoryArchived?(story, archive)
            } else {
                try? await repository.saveEmbeddedLinkArchive(
                    syntheticID: storyID,
                    url: manifest.sourceURL,
                    archive: archive,
                    status: status
                )
            }
            finished += 1
        }
        try? await fileStore.enforceStorageBudget(maxBytes: settings.maxStorageBytes, database: database)
        return finished
    }

    public func archiveSingleStory(_ story: Story, settings: DownloadSettings) async throws -> OfflineStatus {
        if let offlineStatus = await processStagedStoryIfPresent(story, settings: settings) {
            return offlineStatus
        }

        try await repository.updateOfflineStatus(storyID: story.id, status: .downloading)

        if settings.includeComments {
            if let comments = try? await algolia.fetchCommentTree(
                storyID: story.id,
                maxComments: settings.maxCommentsPerStory,
                allowsExpensiveNetworkAccess: !settings.wifiOnly,
                allowsConstrainedNetworkAccess: !settings.respectLowDataMode
            ) {
                try await repository.saveComments(comments, for: story.id)
            }
        }

        do {
            let (archive, status) = try await archiver.archive(story: story, settings: settings)
            let embeddedCount = await archiveEmbeddedLinks(in: story, settings: settings)
            if let archive {
                try await repository.saveArchive(archive, status: status)
                await onStoryArchived?(story, archive)
            } else {
                let resolvedStatus: OfflineStatus = (story.url == nil && embeddedCount > 0) ? .readerCached : status
                try await repository.updateOfflineStatus(storyID: story.id, status: resolvedStatus)
                try await fileStore.enforceStorageBudget(maxBytes: settings.maxStorageBytes, database: database)
                return resolvedStatus
            }
            try await fileStore.enforceStorageBudget(maxBytes: settings.maxStorageBytes, database: database)
            return status
        } catch {
            try await repository.updateOfflineStatus(storyID: story.id, status: .failed)
            throw error
        }
    }

    @discardableResult
    public func archiveEmbeddedLinks(in story: Story, settings: DownloadSettings) async -> Int {
        let links = EmbeddedLinkExtractor.extractArticleLinks(
            from: story.textHTML,
            excluding: story.url,
            maxCount: 5
        )
        var cachedCount = 0
        for url in links {
            let syntheticID = URLSanitizer.stableSyntheticID(for: url)
            if (try? await repository.fetchArchive(storyID: syntheticID)) != nil {
                cachedCount += 1
                continue
            }
            if let (archived, status) = try? await archiver.archiveURL(
                url,
                storyID: syntheticID,
                fallbackTitle: url.host ?? "Linked Article",
                settings: settings
            ), let archived, status.isAvailableOffline {
                try? await repository.saveEmbeddedLinkArchive(
                    syntheticID: syntheticID,
                    url: url,
                    archive: archived,
                    status: status
                )
                cachedCount += 1
            }
        }
        return cachedCount
    }

    /// Two-phase bulk sync:
    /// 1. Concurrently downloads ALL raw articles, images, comments, and up to 5 companion links FIRST.
    /// 2. Processes and AI-cleans every downloaded item 100% offline afterward.
    public func syncTopStories(
        settings: DownloadSettings,
        onProgress: (@Sendable (SyncProgress) async -> Void)? = nil
    ) async throws -> Int {
        if settings.respectLowPowerMode && ProcessInfo.processInfo.isLowPowerModeEnabled {
            return 0
        }
        guard await isNetworkPermitted(settings: settings) else {
            return await processAllPendingStagedOffline(settings: settings)
        }

        let queue = try await fetchPendingTopStories(settings: settings)
        guard !queue.isEmpty else {
            let resumed = await processAllPendingStagedOffline(settings: settings)
            await onProgress?(SyncProgress(phase: .complete, completed: 0, total: 0, currentTitle: "Up to date"))
            return resumed
        }

        let (stagedItems, immediateCount) = await downloadPhaseConcurrently(
            queue: queue,
            settings: settings,
            onProgress: onProgress
        )
        let processedCount = await processPhaseOffline(
            stagedItems: stagedItems,
            settings: settings,
            onProgress: onProgress
        )

        try? await fileStore.enforceStorageBudget(maxBytes: settings.maxStorageBytes, database: database)
        await onProgress?(SyncProgress(phase: .complete, completed: queue.count, total: queue.count, currentTitle: "Complete"))
        return immediateCount + processedCount
    }

    func isNetworkPermitted(settings: DownloadSettings) async -> Bool {
        let snapshot = await currentNetworkSnapshot()
        guard snapshot.isSatisfied else { return false }
        if settings.wifiOnly && snapshot.isExpensive { return false }
        if settings.respectLowDataMode && snapshot.isConstrained { return false }
        return true
    }

    private func currentNetworkSnapshot() async -> NetworkSnapshot {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "Threadbare.NetworkPreflight")
            final class ResumeGate: @unchecked Sendable {
                private let lock = NSLock()
                private var didResume = false
                func claim() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !didResume else { return false }
                    didResume = true
                    return true
                }
            }
            let gate = ResumeGate()
            monitor.pathUpdateHandler = { path in
                guard gate.claim() else { return }
                monitor.cancel()
                continuation.resume(returning: NetworkSnapshot(
                    isSatisfied: path.status == .satisfied,
                    isExpensive: path.isExpensive,
                    isConstrained: path.isConstrained
                ))
            }
            monitor.start(queue: queue)
        }
    }
}

private struct NetworkSnapshot: Sendable {
    let isSatisfied: Bool
    let isExpensive: Bool
    let isConstrained: Bool
}
