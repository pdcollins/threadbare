import Foundation
import HNCore
import Network
import OfflineStorage

public struct SyncProgress: Sendable {
    public let completed: Int
    public let total: Int
    public let currentTitle: String

    public init(completed: Int, total: Int, currentTitle: String) {
        self.completed = completed
        self.total = total
        self.currentTitle = currentTitle
    }
}

/// End-to-end offline sync engine connecting Firebase + Algolia + ArticleArchiver + GRDB + LRU Storage.
/// Fires `onStoryArchived` after each archive so CoreSpotlight indexes offline articles automatically.
public actor OfflineSyncCoordinator {
    private let firebase: FirebaseHNClient
    private let algolia: AlgoliaHNClient
    private let archiver: ArticleArchiver
    private let repository: StoryRepository
    private let fileStore: ArchiveFileStore
    private let database: DatabaseManager
    private let onStoryArchived: (@Sendable (Story, ArchivedArticle) async -> Void)?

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

    public func archiveSingleStory(_ story: Story, settings: DownloadSettings) async throws -> OfflineStatus {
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
                // Pure HN posts (no primary URL) with cached companion links or comments are offline-ready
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

    /// Archives up to 5 external companion article URLs embedded inside an HN post's text body
    /// during both background syncs and on-demand opens so they open instantaneously offline.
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

    public func syncTopStories(
        settings: DownloadSettings,
        onProgress: (@Sendable (SyncProgress) async -> Void)? = nil
    ) async throws -> Int {
        if settings.respectLowPowerMode && ProcessInfo.processInfo.isLowPowerModeEnabled {
            return 0
        }
        guard await isNetworkPermitted(settings: settings) else {
            return 0
        }

        var targets: [Story] = []
        let feeds = settings.feedsToSync.isEmpty ? [FeedType.top] : Array(settings.feedsToSync)
        for feed in feeds {
            let fetched = try await refreshFeed(
                feed,
                limit: settings.storiesPerSync,
                allowsExpensiveNetworkAccess: !settings.wifiOnly,
                allowsConstrainedNetworkAccess: !settings.respectLowDataMode
            )
            targets.append(contentsOf: fetched)
        }

        var seen = Set<Int>()
        let pending = targets.filter { story in
            guard seen.insert(story.id).inserted else { return false }
            return !story.offlineStatus.isAvailableOffline
        }.prefix(settings.storiesPerSync)

        let queue = Array(pending)
        var archivedCount = 0

        for (index, story) in queue.enumerated() {
            try Task.checkCancellation()
            await onProgress?(SyncProgress(completed: index, total: queue.count, currentTitle: story.title))
            if (try? await archiveSingleStory(story, settings: settings))?.isAvailableOffline == true {
                archivedCount += 1
            }
        }

        await onProgress?(SyncProgress(completed: queue.count, total: queue.count, currentTitle: "Complete"))
        return archivedCount
    }

    private func isNetworkPermitted(settings: DownloadSettings) async -> Bool {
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
