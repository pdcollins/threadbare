import Foundation
import HNCore
import OfflineStorage
import os

private let syncLog = Logger(subsystem: "com.threadbare.archiver", category: "OfflineSync")

struct StagedStoryItem: Sendable {
    let queueIndex: Int
    let story: Story
    let hasStagedPrimary: Bool
    let stagedEmbeddedLinks: [(syntheticID: Int, url: URL)]
}

struct QueuedDownloadOutcome: Sendable {
    let queueIndex: Int
    let storyID: Int
    let stagedItem: StagedStoryItem?
    let wasImmediate: Bool
    let immediateIndexed: (Story, ArchivedArticle)?
    let title: String
}

struct DownloadPhaseContext: Sendable {
    let queue: [Story]
    let settings: DownloadSettings
    let downloadOnly: Bool
    let allowWebArchive: Bool
    let canContinueProcessing: (@Sendable () async -> Bool)?
    let onProgress: (@Sendable (SyncProgress) async -> Void)?
}

struct DownloadPhaseResult: Sendable {
    let remainingStagedItems: [StagedStoryItem]
    let immediateCount: Int
    let streamedProcessedCount: Int
    let deferredUpgrades: [DeferredUpgradeItem]
    let indexedEntries: [(Story, ArchivedArticle)]
}

struct PrimaryProcessResult: Sendable {
    let outcome: OfflineSyncCoordinator.StagedProcessOutcome
    let indexed: (Story, ArchivedArticle)?
    let deferredUpgrade: DeferredUpgradeItem?
}

extension OfflineSyncCoordinator {
    static let maxPhase2Workers = 2

    func fetchPendingTopStories(settings: DownloadSettings) async throws -> [Story] {
        var targets: [Story] = []
        let feeds = settings.feedsToSync.isEmpty ? [FeedType.top] : Array(settings.feedsToSync)
        let feedRefreshLimit = max(60, settings.storiesPerSync * 2)

        for feed in feeds {
            let local = (try? await repository.fetchStories(
                feed: feed,
                hideRead: settings.hideReadStories,
                mutedDomains: settings.mutedDomains,
                limit: feedRefreshLimit
            )) ?? []
            let localPending = local.filter { !$0.offlineStatus.isAvailableOffline && $0.offlineStatus != .downloading }
            if localPending.count >= settings.storiesPerSync || local.count >= feedRefreshLimit {
                targets.append(contentsOf: localPending)
            } else {
                let fetched = try await refreshFeed(
                    feed,
                    limit: feedRefreshLimit,
                    allowsExpensiveNetworkAccess: !settings.wifiOnly,
                    allowsConstrainedNetworkAccess: !settings.respectLowDataMode
                )
                let mutedSet = Set(settings.mutedDomains.map { $0.lowercased() })
                let filtered = fetched.filter { story in
                    let isMuted = story.domain.map { mutedSet.contains($0.lowercased()) } ?? false
                    return !isMuted
                        && (!settings.hideReadStories || !story.isRead)
                        && !story.offlineStatus.isAvailableOffline
                        && story.offlineStatus != .downloading
                }
                targets.append(contentsOf: filtered)
            }
        }

        var seen = Set<Int>()
        let deduplicated = targets.filter { seen.insert($0.id).inserted }
        return Array(deduplicated.prefix(settings.storiesPerSync))
    }

    func downloadPhaseConcurrently(_ ctx: DownloadPhaseContext) async -> DownloadPhaseResult {
        guard !Task.isCancelled else {
            return DownloadPhaseResult(
                remainingStagedItems: [], immediateCount: 0, streamedProcessedCount: 0, deferredUpgrades: [], indexedEntries: []
            )
        }
        if !ctx.downloadOnly, await canContinueOfflineWork(check: ctx.canContinueProcessing) {
            await MainActor.run { ReadabilityBridge.shared.prewarm() }
        }
        await ctx.onProgress?(SyncProgress(
            phase: .downloading, completed: 0, total: ctx.queue.count,
            currentTitle: ctx.queue.first?.title ?? "Downloading...",
            queuedStoryIDs: ctx.queue.map(\.id)
        ))

        let (stream, continuation) = AsyncStream<StagedStoryItem>.makeStream()
        let streamerTask: Task<StreamedPhase2Summary, Never>? = ctx.downloadOnly
            ? nil
            : Task.detached(priority: .utility) { [weak self] in
                guard let self else { return StreamedPhase2Summary() }
                return await self.consumeStreamedStagedItems(stream: stream, ctx: ctx)
            }

        let downloadLoop = await executeDownloadTaskGroup(ctx: ctx, streamContinuation: streamerTask != nil ? continuation : nil)
        continuation.finish()

        let streamSummary: StreamedPhase2Summary
        if let streamerTask {
            if Task.isCancelled { streamerTask.cancel() }
            streamSummary = await streamerTask.value
        } else {
            streamSummary = StreamedPhase2Summary()
        }

        let remaining = Self.orderedRemainingStagedItems(
            from: downloadLoop.stagedItems,
            completedPrimaryIDs: streamSummary.completedPrimaryIDs
        )
        return DownloadPhaseResult(
            remainingStagedItems: remaining,
            immediateCount: downloadLoop.immediateCount,
            streamedProcessedCount: streamSummary.completedPrimaryIDs.count,
            deferredUpgrades: streamSummary.deferredUpgrades,
            indexedEntries: downloadLoop.immediateIndexed + streamSummary.indexedEntries
        )
    }

    private struct DownloadLoopSummary {
        var stagedItems: [StagedStoryItem] = []
        var immediateCount = 0
        var immediateIndexed: [(Story, ArchivedArticle)] = []
    }

    private func executeDownloadTaskGroup(
        ctx: DownloadPhaseContext,
        streamContinuation: AsyncStream<StagedStoryItem>.Continuation?
    ) async -> DownloadLoopSummary {
        var summary = DownloadLoopSummary()
        var downloadedCount = 0
        let indexedQueue = Array(ctx.queue.enumerated())

        await withTaskGroup(of: QueuedDownloadOutcome.self) { group in
            var iterator = indexedQueue.makeIterator()
            for _ in 0..<5 {
                guard !Task.isCancelled, let (idx, next) = iterator.next() else { break }
                group.addTask {
                    await self.downloadRawStoryWithLiveProgress(
                        next, queueIndex: idx, total: ctx.queue.count, settings: ctx.settings, onProgress: ctx.onProgress
                    )
                }
            }
            while let outcome = await group.next() {
                if Task.isCancelled { group.cancelAll(); break }
                downloadedCount += 1
                if outcome.wasImmediate { summary.immediateCount += 1 }
                if let pair = outcome.immediateIndexed { summary.immediateIndexed.append(pair) }
                if let staged = outcome.stagedItem {
                    summary.stagedItems.append(staged)
                    if staged.hasStagedPrimary { streamContinuation?.yield(staged) }
                }
                await ctx.onProgress?(SyncProgress(
                    phase: .downloading, completed: downloadedCount, total: ctx.queue.count,
                    currentTitle: outcome.title, storyID: outcome.storyID,
                    storyStage: outcome.stagedItem != nil ? .downloadedPendingProcessing : nil
                ))
                if !Task.isCancelled, let (idx, next) = iterator.next() {
                    group.addTask {
                        await self.downloadRawStoryWithLiveProgress(
                            next, queueIndex: idx, total: ctx.queue.count, settings: ctx.settings, onProgress: ctx.onProgress
                        )
                    }
                }
            }
        }
        return summary
    }

    private static func orderedRemainingStagedItems(
        from stagedItems: [StagedStoryItem],
        completedPrimaryIDs: Set<Int>
    ) -> [StagedStoryItem] {
        stagedItems
            .sorted { $0.queueIndex < $1.queueIndex }
            .compactMap { item in
                let stillNeedsPrimary = item.hasStagedPrimary && !completedPrimaryIDs.contains(item.story.id)
                if !stillNeedsPrimary && item.stagedEmbeddedLinks.isEmpty { return nil }
                return StagedStoryItem(
                    queueIndex: item.queueIndex, story: item.story,
                    hasStagedPrimary: stillNeedsPrimary, stagedEmbeddedLinks: item.stagedEmbeddedLinks
                )
            }
    }

    private func downloadRawStoryWithLiveProgress(
        _ story: Story,
        queueIndex: Int,
        total: Int,
        settings: DownloadSettings,
        onProgress: (@Sendable (SyncProgress) async -> Void)?
    ) async -> QueuedDownloadOutcome {
        await onProgress?(SyncProgress(
            phase: .downloading, completed: 0, total: total,
            currentTitle: story.title, storyID: story.id, storyStage: .downloading(progress: 0.82),
            isStoryStageTickOnly: true
        ))
        return await downloadRawStoryForQueue(story, queueIndex: queueIndex, settings: settings)
    }

    func downloadRawStoryForQueue(
        _ story: Story,
        queueIndex: Int = 0,
        settings: DownloadSettings
    ) async -> QueuedDownloadOutcome {
        guard !Task.isCancelled else {
            return QueuedDownloadOutcome(queueIndex: queueIndex, storyID: story.id, stagedItem: nil, wasImmediate: false, immediateIndexed: nil, title: story.title)
        }
        try? await repository.ensureStoryExists(story)
        try? await repository.updateOfflineStatus(storyID: story.id, status: .downloading)
        await fetchAndSaveCommentsIfNeeded(for: story, settings: settings)
        if Task.isCancelled { return await abortCancelledRawDownload(story, queueIndex: queueIndex) }

        let primary = await stagePrimaryURLIfNeeded(for: story, settings: settings)
        if Task.isCancelled {
            if primary.hasStaged || primary.immediateArchive != nil {
                let stagedItem = primary.hasStaged
                    ? StagedStoryItem(queueIndex: queueIndex, story: story, hasStagedPrimary: true, stagedEmbeddedLinks: [])
                    : nil
                return QueuedDownloadOutcome(
                    queueIndex: queueIndex, storyID: story.id, stagedItem: stagedItem,
                    wasImmediate: primary.immediateArchive != nil,
                    immediateIndexed: primary.immediateArchive.map { (story, $0) }, title: story.title
                )
            }
            return await abortCancelledRawDownload(story, queueIndex: queueIndex)
        }

        let stagedEmbedded = await downloadRawEmbeddedLinks(for: story, settings: settings)
        if !primary.hasStaged && primary.immediateArchive == nil && story.url == nil && stagedEmbedded.isEmpty {
            try? await repository.updateOfflineStatus(storyID: story.id, status: .readerCached)
            return QueuedDownloadOutcome(queueIndex: queueIndex, storyID: story.id, stagedItem: nil, wasImmediate: true, immediateIndexed: nil, title: story.title)
        }
        let item = (primary.hasStaged || !stagedEmbedded.isEmpty)
            ? StagedStoryItem(queueIndex: queueIndex, story: story, hasStagedPrimary: primary.hasStaged, stagedEmbeddedLinks: stagedEmbedded)
            : nil
        return QueuedDownloadOutcome(
            queueIndex: queueIndex, storyID: story.id, stagedItem: item,
            wasImmediate: primary.immediateArchive != nil,
            immediateIndexed: primary.immediateArchive.map { (story, $0) }, title: story.title
        )
    }

    private func fetchAndSaveCommentsIfNeeded(for story: Story, settings: DownloadSettings) async {
        guard settings.includeComments, !Task.isCancelled else { return }
        if let comments = try? await algolia.fetchCommentTree(
            storyID: story.id,
            maxComments: settings.maxCommentsPerStory,
            allowsExpensiveNetworkAccess: !settings.wifiOnly,
            allowsConstrainedNetworkAccess: !settings.respectLowDataMode
        ), !Task.isCancelled {
            try? await repository.saveComments(comments, for: story.id)
        }
    }

    private func abortCancelledRawDownload(_ story: Story, queueIndex: Int) async -> QueuedDownloadOutcome {
        try? await fileStore.removeArchive(for: story.id)
        try? await repository.updateOfflineStatus(storyID: story.id, status: .notDownloaded)
        return QueuedDownloadOutcome(queueIndex: queueIndex, storyID: story.id, stagedItem: nil, wasImmediate: false, immediateIndexed: nil, title: story.title)
    }

    private func stagePrimaryURLIfNeeded(
        for story: Story,
        settings: DownloadSettings
    ) async -> (hasStaged: Bool, immediateArchive: ArchivedArticle?) {
        guard let articleURL = story.url else { return (false, nil) }
        do {
            let outcome = try await archiver.fetchRawURL(
                articleURL, storyID: story.id, fallbackTitle: story.title, settings: settings
            )
            switch outcome {
            case .stagedHTML:
                try? await repository.updateOfflineStatus(storyID: story.id, status: .stagedPendingProcessing)
                return (true, nil)
            case .immediateArchive(let archive, let status):
                try? await repository.saveArchive(archive, status: status)
                return (false, archive)
            case .unavailable(let status):
                guard !Task.isCancelled else { return (false, nil) }
                _ = try? await repository.updateOfflineStatusIfUnarchived(storyID: story.id, status: status)
                return (false, nil)
            }
        } catch {
            if !Task.isCancelled {
                syncLog.error("Failed staging story \(story.id): \(error.localizedDescription, privacy: .public)")
                _ = try? await repository.updateOfflineStatusIfUnarchived(storyID: story.id, status: .failed)
            }
            return (false, nil)
        }
    }

    func downloadRawEmbeddedLinks(
        for story: Story,
        settings: DownloadSettings
    ) async -> [(syntheticID: Int, url: URL)] {
        let links = EmbeddedLinkExtractor.extractArticleLinks(from: story.textHTML, excluding: story.url, maxCount: 5)
        var staged: [(syntheticID: Int, url: URL)] = []
        for url in links {
            let syntheticID = URLSanitizer.stableSyntheticID(for: url)
            if (try? await repository.fetchArchive(storyID: syntheticID)) != nil { continue }
            guard let outcome = try? await archiver.fetchRawURL(
                url, storyID: syntheticID, fallbackTitle: url.host ?? "Linked Article", settings: settings
            ) else { continue }
            switch outcome {
            case .stagedHTML:
                staged.append((syntheticID, url))
            case .immediateArchive(let archive, let status):
                try? await repository.saveEmbeddedLinkArchive(
                    syntheticID: syntheticID, url: url, archive: archive, status: status
                )
            case .unavailable:
                break
            }
        }
        return staged
    }

    enum StagedProcessOutcome: Sendable {
        case succeeded
        case failed
        case paused
    }

    func processPrimaryStagedItem(
        _ item: StagedStoryItem,
        settings: DownloadSettings,
        allowWebArchive: Bool
    ) async -> PrimaryProcessResult {
        guard item.hasStagedPrimary else {
            if item.story.url == nil {
                try? await repository.updateOfflineStatus(storyID: item.story.id, status: .readerCached)
                return PrimaryProcessResult(outcome: .succeeded, indexed: nil, deferredUpgrade: nil)
            }
            return PrimaryProcessResult(outcome: .failed, indexed: nil, deferredUpgrade: nil)
        }
        if Task.isCancelled { return PrimaryProcessResult(outcome: .paused, indexed: nil, deferredUpgrade: nil) }
        if !archiver.hasStagedRawPayload(storyID: item.story.id),
           (try? await repository.fetchArchive(storyID: item.story.id)) != nil {
            _ = try? await repository.updateOfflineStatusIfUnarchived(storyID: item.story.id, status: .failed)
            return PrimaryProcessResult(outcome: .succeeded, indexed: nil, deferredUpgrade: nil)
        }
        if let result = try? await archiver.processStagedArticleFastOffline(
            storyID: item.story.id, settings: settings, allowOnlineWebArchive: allowWebArchive, deferUpgrades: true
        ) {
            return await persistPrimaryResult(result, for: item.story)
        }
        if Task.isCancelled {
            try? await repository.updateOfflineStatus(storyID: item.story.id, status: .stagedPendingProcessing)
            return PrimaryProcessResult(outcome: .paused, indexed: nil, deferredUpgrade: nil)
        }
        let resolved = (try? await repository.updateOfflineStatusIfUnarchived(storyID: item.story.id, status: .failed)) ?? .failed
        let finalOutcome: StagedProcessOutcome = resolved != .failed && resolved != .commentsOnlyPaywalled ? .succeeded : .failed
        return PrimaryProcessResult(outcome: finalOutcome, indexed: nil, deferredUpgrade: nil)
    }

    private func persistPrimaryResult(
        _ result: StagedProcessingResult,
        for story: Story
    ) async -> PrimaryProcessResult {
        if result.status == .stagedPendingProcessing || Task.isCancelled {
            try? await repository.updateOfflineStatus(storyID: story.id, status: .stagedPendingProcessing)
            return PrimaryProcessResult(outcome: .paused, indexed: nil, deferredUpgrade: nil)
        }
        guard let archive = result.archive else {
            let resolved = (try? await repository.updateOfflineStatusIfUnarchived(storyID: story.id, status: .failed)) ?? .failed
            let finalOutcome: StagedProcessOutcome = resolved != .failed && resolved != .commentsOnlyPaywalled ? .succeeded : .failed
            return PrimaryProcessResult(outcome: finalOutcome, indexed: nil, deferredUpgrade: nil)
        }
        try? await repository.saveArchive(archive, status: result.status)
        let upgrade: DeferredUpgradeItem? = (result.needsWebArchiveUpgrade || result.needsIntelligencePolish)
            ? DeferredUpgradeItem(
                story: story, storyID: story.id, sourceURL: archive.sourceURL,
                currentWebPath: archive.webArchivePath, hasReaderHTML: archive.readerHTMLPath != nil,
                needsWebArchive: result.needsWebArchiveUpgrade, needsIntelligence: result.needsIntelligencePolish
            )
            : nil
        return PrimaryProcessResult(outcome: .succeeded, indexed: (story, archive), deferredUpgrade: upgrade)
    }
}
