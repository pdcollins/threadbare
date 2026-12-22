import Foundation
import HNCore
import Network
import OfflineStorage

public struct SyncProgress: Sendable {
    public let completed: Int
    public let total: Int
    public let currentTitle: String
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

    public func refreshFeed(_ feed: FeedType, limit: Int = 50) async throws -> [Story] {
        let ids = try await firebase.fetchStoryIDs(for: feed, limit: limit)
        let stories = try await firebase.fetchStories(ids: ids, feed: feed)
        try await repository.upsertStories(stories, for: feed)
        return try await repository.fetchStories(feed: feed, limit: limit)
    }

    public func archiveSingleStory(_ story: Story, settings: DownloadSettings) async throws -> OfflineStatus {
        try await repository.updateOfflineStatus(storyID: story.id, status: .downloading)

        if settings.includeComments {
            if let comments = try? await algolia.fetchCommentTree(
                storyID: story.id,
                maxComments: settings.maxCommentsPerStory
            ) {
                try await repository.saveComments(comments, for: story.id)
            }
        }

        do {
            let (archive, status) = try await archiver.archive(story: story, settings: settings)
            if let archive {
                try await repository.saveArchive(archive, status: status)
                await onStoryArchived?(story, archive)
            } else {
                try await repository.updateOfflineStatus(storyID: story.id, status: status)
            }
            try await fileStore.enforceStorageBudget(maxBytes: settings.maxStorageBytes, database: database)
            return status
        } catch {
            try await repository.updateOfflineStatus(storyID: story.id, status: .failed)
            throw error
        }
    }

    public func syncTopStories(
        settings: DownloadSettings,
        onProgress: (@Sendable (SyncProgress) async -> Void)? = nil
    ) async throws -> Int {
        if settings.respectLowPowerMode && ProcessInfo.processInfo.isLowPowerModeEnabled {
            return 0
        }

        var targets: [Story] = []
        for feed in settings.feedsToSync {
            let fetched = try await refreshFeed(feed, limit: settings.storiesPerSync)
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
}
