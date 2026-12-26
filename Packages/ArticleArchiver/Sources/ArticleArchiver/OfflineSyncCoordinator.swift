import Foundation
import HNCore
import Network
import OfflineStorage

public enum SyncPhase: String, Sendable {
    case downloading
    case processing
    case downloadedAwaitingForeground
    case complete

    public var label: String {
        switch self {
        case .downloading: "Downloading"
        case .processing: "Processing offline"
        case .downloadedAwaitingForeground: "Downloaded · Ready to format"
        case .complete: "Complete"
        }
    }
}

public enum StorySyncStage: Equatable, Sendable {
    case downloading(progress: Double)
    case downloadedPendingProcessing
    case processing(progress: Double)
}

public struct SyncProgress: Sendable {
    public let phase: SyncPhase
    public let completed: Int
    public let total: Int
    public let currentTitle: String
    public let storyID: Int?
    public let storyStage: StorySyncStage?
    public let queuedStoryIDs: [Int]?
    /// True for intra-story animation ticks that should only update a row's ring
    /// and never overwrite overall batch completion counts or Live Activities.
    public let isStoryStageTickOnly: Bool

    public init(
        phase: SyncPhase = .downloading,
        completed: Int,
        total: Int,
        currentTitle: String,
        storyID: Int? = nil,
        storyStage: StorySyncStage? = nil,
        queuedStoryIDs: [Int]? = nil,
        isStoryStageTickOnly: Bool = false
    ) {
        self.phase = phase
        self.completed = completed
        self.total = total
        self.currentTitle = currentTitle
        self.storyID = storyID
        self.storyStage = storyStage
        self.queuedStoryIDs = queuedStoryIDs
        self.isStoryStageTickOnly = isStoryStageTickOnly
    }
}

/// End-to-end offline sync engine connecting Firebase + Algolia + ArticleArchiver + GRDB + LRU Storage.
/// Bulk syncs separate network I/O from offline formatting and deferred upgrades:
/// - **Phase 1 (Network First):** Concurrently downloads ALL raw HTML/PDF, full-res images, comments, and up to 5
///   companion links per story straight to disk (finalizing `skipReadability` specialized payloads immediately).
/// - **Phase 2a (Pipelined Offline Clean Reader):** Runs Readability.js + SwiftSoup sanitization across
///   concurrent off-actor workers in user-priority order (primary articles before embedded links).
/// - **Phase 2b (Deferred Upgrades):** Quietly upgrades `.webarchive` captures (pooled `WKWebView`s) and
///   progressive on-device Apple Intelligence polish without blocking Clean Reader availability.
public actor OfflineSyncCoordinator {
    let firebase: FirebaseHNClient
    let algolia: AlgoliaHNClient
    let archiver: ArticleArchiver
    let repository: StoryRepository
    let fileStore: ArchiveFileStore
    let database: DatabaseManager
    let onStoryArchived: (@Sendable (Story, ArchivedArticle) async -> Void)?
    let onBatchArchived: (@Sendable ([(Story, ArchivedArticle)]) async -> Void)?
    var onDeferredUpgradeComplete: (@Sendable () async -> Void)?
    var deferredUpgradeTask: Task<Void, Never>?
    var cachedFeedIDs: [FeedType: [Int]] = [:]

    public init(
        firebase: FirebaseHNClient,
        algolia: AlgoliaHNClient,
        archiver: ArticleArchiver,
        repository: StoryRepository,
        fileStore: ArchiveFileStore,
        database: DatabaseManager,
        onStoryArchived: (@Sendable (Story, ArchivedArticle) async -> Void)? = nil,
        onBatchArchived: (@Sendable ([(Story, ArchivedArticle)]) async -> Void)? = nil,
        onDeferredUpgradeComplete: (@Sendable () async -> Void)? = nil
    ) {
        self.firebase = firebase
        self.algolia = algolia
        self.archiver = archiver
        self.repository = repository
        self.fileStore = fileStore
        self.database = database
        self.onStoryArchived = onStoryArchived
        self.onBatchArchived = onBatchArchived
        self.onDeferredUpgradeComplete = onDeferredUpgradeComplete
    }

    public func setOnDeferredUpgradeComplete(_ handler: (@Sendable () async -> Void)?) {
        self.onDeferredUpgradeComplete = handler
    }

    /// Processes a single story immediately from disk if it was already staged during Phase 1 (100% offline),
    /// scheduling any online WebArchive / Apple Intelligence upgrade in Phase 2b so reading opens immediately.
    public func processStagedStoryIfPresent(_ story: Story, settings: DownloadSettings) async -> OfflineStatus? {
        guard archiver.hasStagedRawPayload(storyID: story.id) else { return nil }
        let allowWebArchive = await isNetworkPermitted(settings: settings)
        guard let result = try? await archiver.processStagedArticleFastOffline(
            storyID: story.id,
            settings: settings,
            allowOnlineWebArchive: allowWebArchive,
            deferUpgrades: true
        ) else {
            if !Task.isCancelled {
                await archiver.discardStagedManifest(storyID: story.id)
                let resolved = (try? await repository.updateOfflineStatusIfUnarchived(storyID: story.id, status: .failed)) ?? .failed
                return resolved == .failed ? nil : resolved
            }
            return nil
        }
        if result.status == .stagedPendingProcessing { return .stagedPendingProcessing }
        guard let archive = result.archive else {
            if !Task.isCancelled {
                return (try? await repository.updateOfflineStatusIfUnarchived(storyID: story.id, status: .failed)) ?? .failed
            }
            return .failed
        }
        try? await repository.saveArchive(archive, status: result.status)
        notifyIndexedEntries([(story, archive)])
        if result.needsWebArchiveUpgrade || result.needsIntelligencePolish {
            enqueueDeferredUpgrades(
                [DeferredUpgradeItem(
                    story: story, storyID: story.id, sourceURL: archive.sourceURL,
                    currentWebPath: archive.webArchivePath, hasReaderHTML: archive.readerHTMLPath != nil,
                    needsWebArchive: result.needsWebArchiveUpgrade, needsIntelligence: result.needsIntelligencePolish
                )],
                settings: settings,
                canContinueProcessing: nil
            )
        }
        return result.status
    }

    public func archiveSingleStory(
        _ story: Story,
        settings: DownloadSettings,
        onStageChange: (@Sendable (StorySyncStage) async -> Void)? = nil
    ) async throws -> OfflineStatus {
        try? await repository.ensureStoryExists(story)
        if let offlineStatus = await processStagedStoryIfPresent(story, settings: settings) {
            return offlineStatus
        }

        try await repository.updateOfflineStatus(storyID: story.id, status: .downloading)
        await onStageChange?(.downloading(progress: 0.82))
        let outcome = await downloadRawStoryForQueue(story, settings: settings)

        if let stagedItem = outcome.stagedItem {
            await onStageChange?(.downloadedPendingProcessing)
            await onStageChange?(.processing(progress: 0.85))
            let allowWebArchive = await isNetworkPermitted(settings: settings)
            let primaryResult = await processPrimaryStagedItem(
                stagedItem, settings: settings, allowWebArchive: allowWebArchive
            )
            if let indexed = primaryResult.indexed { notifyIndexedEntries([indexed]) }
            if let upgrade = primaryResult.deferredUpgrade {
                enqueueDeferredUpgrades([upgrade], settings: settings, canContinueProcessing: nil)
            }
            if !stagedItem.stagedEmbeddedLinks.isEmpty && primaryResult.outcome == .succeeded {
                let links = stagedItem.stagedEmbeddedLinks
                Task.detached(priority: .utility) { [weak self] in
                    _ = await self?.processStagedEmbeddedLinks(links, settings: settings)
                }
            }
            scheduleStorageBudgetEnforcement(maxBytes: settings.maxStorageBytes)
            if primaryResult.outcome == .paused { return .stagedPendingProcessing }
            if primaryResult.outcome == .succeeded, let refreshed = try? await repository.fetchStory(id: story.id) {
                return refreshed.offlineStatus
            }
            return primaryResult.outcome == .succeeded ? .readerCached : .failed
        }

        scheduleStorageBudgetEnforcement(maxBytes: settings.maxStorageBytes)
        if let refreshed = try? await repository.fetchStory(id: story.id) {
            return refreshed.offlineStatus
        }
        return outcome.wasImmediate ? .pdfCached : .failed
    }

    /// Two-phase bulk sync with foreground streaming, pipelined Phase 2a, and deferred Phase 2b upgrades.
    public func syncTopStories(
        settings: DownloadSettings,
        downloadOnly: Bool = false,
        refreshFeedsFirst: Bool = false,
        canContinueProcessing: (@Sendable () async -> Bool)? = nil,
        onProgress: (@Sendable (SyncProgress) async -> Void)? = nil
    ) async throws -> Int {
        if settings.respectLowPowerMode && ProcessInfo.processInfo.isLowPowerModeEnabled {
            return 0
        }
        guard await isNetworkPermitted(settings: settings) else {
            return await drainStagedIfPermitted(
                settings: settings,
                downloadOnly: downloadOnly,
                allowOnlineWebArchive: false,
                canContinueProcessing: canContinueProcessing,
                onProgress: onProgress
            )
        }

        if refreshFeedsFirst {
            try? await repository.repairStaleDownloadingStatuses(fileStore: fileStore)
        }
        let queue = try await fetchPendingTopStories(settings: settings, refreshFeedsFirst: refreshFeedsFirst)
        guard !queue.isEmpty else {
            let resumed = await drainStagedIfPermitted(
                settings: settings,
                downloadOnly: downloadOnly,
                allowOnlineWebArchive: true,
                canContinueProcessing: canContinueProcessing,
                onProgress: onProgress
            )
            if resumed == 0 {
                await onProgress?(SyncProgress(phase: .complete, completed: 0, total: 0, currentTitle: "Up to date"))
            }
            return resumed
        }

        return await runBulkDownloadAndProcess(
            queue: queue,
            settings: settings,
            downloadOnly: downloadOnly,
            canContinueProcessing: canContinueProcessing,
            onProgress: onProgress
        )
    }
}

public extension OfflineSyncCoordinator {
    func refreshFeed(
        _ feed: FeedType,
        limit: Int = 30,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsConstrainedNetworkAccess: Bool = true
    ) async throws -> [Story] {
        let allIDs = try await firebase.fetchStoryIDs(
            for: feed,
            limit: 500,
            allowsExpensiveNetworkAccess: allowsExpensiveNetworkAccess,
            allowsConstrainedNetworkAccess: allowsConstrainedNetworkAccess
        )
        cachedFeedIDs[feed] = allIDs
        let pageIDs = Array(allIDs.prefix(limit))
        let stories = try await firebase.fetchStories(
            ids: pageIDs,
            feed: feed,
            allowsExpensiveNetworkAccess: allowsExpensiveNetworkAccess,
            allowsConstrainedNetworkAccess: allowsConstrainedNetworkAccess
        )
        try await repository.upsertStories(stories, for: feed)
        return try await repository.fetchStories(feed: feed, limit: limit)
    }

    /// Predictively selects the next uncached, unread story in `feed` when the user's unread offline buffer
    /// drops below `settings.storiesPerSync` (e.g. reading story #1 when Top 10 are cached queues story #11).
    func nextPredictiveStoryToPrefetch(
        in feed: FeedType,
        settings: DownloadSettings
    ) async -> Story? {
        guard settings.enablePredictivePrefetch else { return nil }
        if settings.respectLowPowerMode && ProcessInfo.processInfo.isLowPowerModeEnabled { return nil }
        guard await isNetworkPermitted(settings: settings) else { return nil }

        let stories = (try? await repository.fetchStories(
            feed: feed,
            mutedDomains: settings.mutedDomains,
            limit: max(50, settings.storiesPerSync + 20)
        )) ?? []
        let unreadOfflineCount = stories.filter { !$0.isRead && $0.offlineStatus.isAvailableOffline }.count
        guard unreadOfflineCount < settings.storiesPerSync else { return nil }

        return stories.first { story in
            !story.isRead
                && !story.offlineStatus.isAvailableOffline
                && story.offlineStatus != .downloading
                && story.offlineStatus != .failed
        }
    }

    @discardableResult
    func archiveEmbeddedLinks(in story: Story, settings: DownloadSettings) async -> Int {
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
                url, storyID: syntheticID, fallbackTitle: url.host ?? "Linked Article", settings: settings
            ), let archived, status.isAvailableOffline {
                try? await repository.saveEmbeddedLinkArchive(
                    syntheticID: syntheticID, url: url, archive: archived, status: status
                )
                cachedCount += 1
            }
        }
        return cachedCount
    }

    func hasMoreFeedPages(for feed: FeedType, loadedCount: Int) -> Bool {
        guard let allIDs = cachedFeedIDs[feed] else { return loadedCount < 200 }
        return loadedCount < allIDs.count
    }

    /// Fetches the next page of Hacker News stories from the cached ranked ID list and appends to SQLite.
    func fetchNextFeedPage(
        _ feed: FeedType,
        loadedCount: Int,
        pageSize: Int = 30
    ) async throws -> [Story] {
        let allIDs: [Int]
        if let existing = cachedFeedIDs[feed], !existing.isEmpty {
            allIDs = existing
        } else {
            let fetched = try await firebase.fetchStoryIDs(for: feed, limit: 500)
            cachedFeedIDs[feed] = fetched
            allIDs = fetched
        }
        guard loadedCount < allIDs.count else { return [] }
        let upperBound = min(allIDs.count, loadedCount + pageSize)
        let sliceIDs = Array(allIDs[loadedCount..<upperBound])
        guard !sliceIDs.isEmpty else { return [] }

        let fetched = try await firebase.fetchStories(ids: sliceIDs, feed: feed)
        try await repository.appendFeedStories(fetched, for: feed, startingRank: loadedCount)
        return try await repository.fetchStories(feed: feed, limit: upperBound)
    }
}

extension OfflineSyncCoordinator {
    func notifyIndexedEntries(_ entries: [(Story, ArchivedArticle)]) {
        guard !entries.isEmpty else { return }
        if let onBatchArchived {
            Task.detached(priority: .utility) { await onBatchArchived(entries) }
        } else if let onStoryArchived {
            Task.detached(priority: .utility) {
                for (story, archive) in entries { await onStoryArchived(story, archive) }
            }
        }
    }

    func scheduleStorageBudgetEnforcement(maxBytes: Int64) {
        let store = fileStore
        let dbRef = database
        Task.detached(priority: .background) {
            try? await store.enforceStorageBudget(maxBytes: maxBytes, database: dbRef)
        }
    }
}
