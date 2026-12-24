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
    private var cachedFeedIDs: [FeedType: [Int]] = [:]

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

    /// Processes a single story immediately from disk if it was already staged during Phase 1 (100% offline,
    /// or also captures Full Page WebArchive if currently online).
    public func processStagedStoryIfPresent(_ story: Story, settings: DownloadSettings) async -> OfflineStatus? {
        guard await archiver.hasStagedRawPayload(storyID: story.id) else { return nil }
        let allowWebArchive = await isNetworkPermitted(settings: settings)
        guard let (archive, status) = try? await archiver.processStagedArticleOffline(
            storyID: story.id,
            settings: settings,
            allowOnlineWebArchive: allowWebArchive
        ), let archive else {
            return nil
        }
        try? await repository.saveArchive(archive, status: status)
        await onStoryArchived?(story, archive)
        return status
    }

    /// Finishes processing any leftover `raw_manifest.json` files on disk (e.g., downloaded in the background
    /// or paused when switching apps), pausing cleanly without deleting staged files if `canContinueProcessing` returns `false`.
    @discardableResult
    public func processAllPendingStagedOffline(
        settings: DownloadSettings,
        allowOnlineWebArchive: Bool = false,
        canContinueProcessing: (@Sendable () async -> Bool)? = nil,
        onProgress: (@Sendable (SyncProgress) async -> Void)? = nil
    ) async -> Int {
        let stagedIDs = await fileStore.listStagedStoryIDs()
        guard !stagedIDs.isEmpty else { return 0 }
        let allowWeb: Bool
        if allowOnlineWebArchive {
            allowWeb = await isNetworkPermitted(settings: settings)
        } else {
            allowWeb = false
        }
        let total = stagedIDs.count
        var finished = 0
        var paused = false

        for (index, storyID) in stagedIDs.enumerated() {
            let canContinue: Bool
            if Task.isCancelled {
                canContinue = false
            } else if let check = canContinueProcessing {
                canContinue = await check()
            } else {
                canContinue = true
            }
            if !canContinue {
                paused = true
                let remaining = total - index
                await onProgress?(SyncProgress(
                    phase: .downloadedAwaitingForeground,
                    completed: index,
                    total: total,
                    currentTitle: "\(remaining) \(remaining == 1 ? "post" : "posts") ready to format when reopened"
                ))
                break
            }
            guard let manifest = await archiver.loadStagedManifest(storyID: storyID) else { continue }
            let story = try? await repository.fetchStory(id: storyID)
            let displayTitle = story?.title ?? manifest.fallbackTitle
            await onProgress?(SyncProgress(
                phase: .processing,
                completed: index,
                total: total,
                currentTitle: displayTitle,
                storyID: storyID,
                storyStage: .processing(progress: 0.25)
            ))
            let ticker = Task {
                for step in [0.55, 0.82] {
                    try? await Task.sleep(for: .milliseconds(550))
                    guard !Task.isCancelled else { return }
                    await onProgress?(SyncProgress(
                        phase: .processing,
                        completed: index,
                        total: total,
                        currentTitle: displayTitle,
                        storyID: storyID,
                        storyStage: .processing(progress: step),
                        isStoryStageTickOnly: true
                    ))
                }
            }
            let result = try? await archiver.processStagedArticleOffline(
                storyID: storyID,
                settings: settings,
                allowOnlineWebArchive: allowWeb
            )
            ticker.cancel()
            await ticker.value

            if let (archive, status) = result {
                if status == .stagedPendingProcessing {
                    paused = true
                    let remaining = total - index
                    await onProgress?(SyncProgress(
                        phase: .downloadedAwaitingForeground,
                        completed: index,
                        total: total,
                        currentTitle: "\(remaining) \(remaining == 1 ? "post" : "posts") ready to format when reopened"
                    ))
                    break
                }
                if let archive {
                    if let story {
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
                } else if !Task.isCancelled {
                    try? await repository.updateOfflineStatus(storyID: storyID, status: .failed)
                }
            } else if !Task.isCancelled {
                try? await repository.updateOfflineStatus(storyID: storyID, status: .failed)
            }

            await onProgress?(SyncProgress(
                phase: .processing,
                completed: index + 1,
                total: total,
                currentTitle: displayTitle,
                storyID: storyID,
                storyStage: nil
            ))
        }
        try? await fileStore.enforceStorageBudget(maxBytes: settings.maxStorageBytes, database: database)
        if !paused {
            await onProgress?(SyncProgress(phase: .complete, completed: total, total: total, currentTitle: "Complete"))
        }
        return finished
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
        await onStageChange?(.downloading(progress: 0.18))
        let downloadTicker = Task {
            for step in [0.42, 0.68, 0.86] {
                try? await Task.sleep(for: .milliseconds(380))
                guard !Task.isCancelled else { return }
                await onStageChange?(.downloading(progress: step))
            }
        }
        let outcome = await downloadRawStoryForQueue(story, settings: settings)
        downloadTicker.cancel()
        await downloadTicker.value

        if let stagedItem = outcome.stagedItem {
            await onStageChange?(.downloadedPendingProcessing)
            try? await Task.sleep(for: .milliseconds(160))
            await onStageChange?(.processing(progress: 0.25))
            let processTicker = Task {
                for step in [0.55, 0.82] {
                    try? await Task.sleep(for: .milliseconds(450))
                    guard !Task.isCancelled else { return }
                    await onStageChange?(.processing(progress: step))
                }
            }
            let allowWebArchive = await isNetworkPermitted(settings: settings)
            let processOutcome = await processSingleStagedItem(
                stagedItem,
                settings: settings,
                allowWebArchive: allowWebArchive
            )
            processTicker.cancel()
            await processTicker.value

            try? await fileStore.enforceStorageBudget(maxBytes: settings.maxStorageBytes, database: database)
            if processOutcome == .paused {
                return .stagedPendingProcessing
            }
            if processOutcome == .succeeded, let refreshed = try? await repository.fetchStory(id: story.id) {
                return refreshed.offlineStatus
            }
            return processOutcome == .succeeded ? .readerCached : .failed
        }

        try? await fileStore.enforceStorageBudget(maxBytes: settings.maxStorageBytes, database: database)
        if let refreshed = try? await repository.fetchStory(id: story.id) {
            return refreshed.offlineStatus
        }
        return outcome.wasImmediate ? .pdfCached : .failed
    }

    /// Predictively selects the next uncached, unread story in `feed` when the user's unread offline buffer
    /// drops below `settings.storiesPerSync` (e.g. reading story #1 when Top 10 are cached queues story #11).
    public func nextPredictiveStoryToPrefetch(
        in feed: FeedType,
        settings: DownloadSettings
    ) async -> Story? {
        guard settings.enablePredictivePrefetch else { return nil }
        if settings.respectLowPowerMode && ProcessInfo.processInfo.isLowPowerModeEnabled {
            return nil
        }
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
    /// 1. Concurrently downloads ALL raw articles, images, comments, and up to 5 companion links FIRST (runs in foreground or background).
    /// 2. Processes and AI-cleans every downloaded item 100% offline when the app is open in the foreground
    ///    (pausing cleanly without losing staged files if `downloadOnly` is true or `canContinueProcessing` returns `false`).
    public func syncTopStories(
        settings: DownloadSettings,
        downloadOnly: Bool = false,
        canContinueProcessing: (@Sendable () async -> Bool)? = nil,
        onProgress: (@Sendable (SyncProgress) async -> Void)? = nil
    ) async throws -> Int {
        if settings.respectLowPowerMode && ProcessInfo.processInfo.isLowPowerModeEnabled {
            return 0
        }
        guard await isNetworkPermitted(settings: settings) else {
            guard !downloadOnly else { return 0 }
            let canProcess = if let check = canContinueProcessing { await check() } else { true }
            guard canProcess else { return 0 }
            return await processAllPendingStagedOffline(
                settings: settings,
                allowOnlineWebArchive: false,
                canContinueProcessing: canContinueProcessing,
                onProgress: onProgress
            )
        }

        let queue = try await fetchPendingTopStories(settings: settings)
        guard !queue.isEmpty else {
            if !downloadOnly {
                let canProcess = if let check = canContinueProcessing { await check() } else { true }
                if canProcess {
                    let resumed = await processAllPendingStagedOffline(
                        settings: settings,
                        allowOnlineWebArchive: true,
                        canContinueProcessing: canContinueProcessing,
                        onProgress: onProgress
                    )
                    if resumed == 0 {
                        await onProgress?(SyncProgress(phase: .complete, completed: 0, total: 0, currentTitle: "Up to date"))
                    }
                    return resumed
                }
            }
            await onProgress?(SyncProgress(phase: .complete, completed: 0, total: 0, currentTitle: "Up to date"))
            return 0
        }

        let (stagedItems, immediateCount) = await downloadPhaseConcurrently(
            queue: queue,
            settings: settings,
            onProgress: onProgress
        )

        let shouldSkipProcessing: Bool
        if downloadOnly || Task.isCancelled {
            shouldSkipProcessing = true
        } else if let check = canContinueProcessing {
            shouldSkipProcessing = !(await check())
        } else {
            shouldSkipProcessing = false
        }
        if shouldSkipProcessing {
            if !stagedItems.isEmpty {
                await onProgress?(SyncProgress(
                    phase: .downloadedAwaitingForeground,
                    completed: stagedItems.count,
                    total: stagedItems.count,
                    currentTitle: "\(stagedItems.count) \(stagedItems.count == 1 ? "post" : "posts") downloaded · Open Threadbare to format"
                ))
            } else {
                await onProgress?(SyncProgress(phase: .complete, completed: queue.count, total: queue.count, currentTitle: "Complete"))
            }
            try? await fileStore.enforceStorageBudget(maxBytes: settings.maxStorageBytes, database: database)
            return immediateCount + stagedItems.count
        }

        let (processedCount, pausedInBackground) = await processPhaseOffline(
            stagedItems: stagedItems,
            settings: settings,
            canContinueProcessing: canContinueProcessing,
            onProgress: onProgress
        )

        try? await fileStore.enforceStorageBudget(maxBytes: settings.maxStorageBytes, database: database)
        if !pausedInBackground {
            await onProgress?(SyncProgress(phase: .complete, completed: queue.count, total: queue.count, currentTitle: "Complete"))
        }
        return immediateCount + processedCount
    }
}

extension OfflineSyncCoordinator {
    public func hasMoreFeedPages(for feed: FeedType, loadedCount: Int) -> Bool {
        guard let allIDs = cachedFeedIDs[feed] else { return loadedCount < 200 }
        return loadedCount < allIDs.count
    }

    /// Fetches the next page of Hacker News stories from the cached ranked ID list and appends to SQLite.
    public func fetchNextFeedPage(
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
