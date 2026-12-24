import Foundation
import HNCore
import OfflineStorage
import os

private let syncLog = Logger(subsystem: "com.threadbare.archiver", category: "OfflineSync")

struct StagedStoryItem: Sendable {
    let story: Story
    let hasStagedPrimary: Bool
    let stagedEmbeddedLinks: [(syntheticID: Int, url: URL)]
}

struct QueuedDownloadOutcome: Sendable {
    let storyID: Int
    let stagedItem: StagedStoryItem?
    let wasImmediate: Bool
    let title: String
}

extension OfflineSyncCoordinator {
    func fetchPendingTopStories(settings: DownloadSettings) async throws -> [Story] {
        var targets: [Story] = []
        let feeds = settings.feedsToSync.isEmpty ? [FeedType.top] : Array(settings.feedsToSync)
        let feedRefreshLimit = max(60, settings.storiesPerSync * 2)

        for feed in feeds {
            // When the user already has this feed loaded locally, preserve their visible list order
            // instead of silently refreshing and reordering posts while they look at the screen.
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

    func downloadPhaseConcurrently(
        queue: [Story],
        settings: DownloadSettings,
        onProgress: (@Sendable (SyncProgress) async -> Void)?
    ) async -> ([StagedStoryItem], Int) {
        var stagedItems: [StagedStoryItem] = []
        var immediateCount = 0
        var downloadedCount = 0

        guard !Task.isCancelled else { return ([], 0) }
        // Immediately mark all queued stories as downloading so every row in the batch shows live progress
        await onProgress?(SyncProgress(
            phase: .downloading,
            completed: 0,
            total: queue.count,
            currentTitle: queue.first?.title ?? "Downloading...",
            queuedStoryIDs: queue.map(\.id)
        ))

        await withTaskGroup(of: QueuedDownloadOutcome.self) { group in
            var iterator = queue.makeIterator()
            for _ in 0..<5 {
                guard !Task.isCancelled, let next = iterator.next() else { break }
                group.addTask {
                    await self.downloadRawStoryWithLiveProgress(
                        next, total: queue.count, settings: settings, onProgress: onProgress
                    )
                }
            }

            while let outcome = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                downloadedCount += 1
                if outcome.wasImmediate { immediateCount += 1 }
                if let staged = outcome.stagedItem { stagedItems.append(staged) }
                await onProgress?(SyncProgress(
                    phase: .downloading,
                    completed: downloadedCount,
                    total: queue.count,
                    currentTitle: outcome.title,
                    storyID: outcome.storyID,
                    storyStage: outcome.stagedItem != nil ? .downloadedPendingProcessing : nil
                ))
                if !Task.isCancelled, let next = iterator.next() {
                    group.addTask {
                        await self.downloadRawStoryWithLiveProgress(
                            next, total: queue.count, settings: settings, onProgress: onProgress
                        )
                    }
                }
            }
        }
        return (stagedItems, immediateCount)
    }

    private func downloadRawStoryWithLiveProgress(
        _ story: Story,
        total: Int,
        settings: DownloadSettings,
        onProgress: (@Sendable (SyncProgress) async -> Void)?
    ) async -> QueuedDownloadOutcome {
        await onProgress?(SyncProgress(
            phase: .downloading, completed: 0, total: total,
            currentTitle: story.title, storyID: story.id, storyStage: .downloading(progress: 0.25),
            isStoryStageTickOnly: true
        ))
        let ticker = Task {
            for step in [0.52, 0.78] {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                await onProgress?(SyncProgress(
                    phase: .downloading, completed: 0, total: total,
                    currentTitle: story.title, storyID: story.id, storyStage: .downloading(progress: step),
                    isStoryStageTickOnly: true
                ))
            }
        }
        let outcome = await downloadRawStoryForQueue(story, settings: settings)
        ticker.cancel()
        await ticker.value
        return outcome
    }

    func processPhaseOffline(
        stagedItems: [StagedStoryItem],
        settings: DownloadSettings,
        canContinueProcessing: (@Sendable () async -> Bool)? = nil,
        onProgress: (@Sendable (SyncProgress) async -> Void)?
    ) async -> (processedCount: Int, pausedForBackground: Bool) {
        guard !stagedItems.isEmpty else { return (0, false) }
        let allowWebArchive = await isNetworkPermitted(settings: settings)
        var processedCount = 0

        for (index, item) in stagedItems.enumerated() {
            if Task.isCancelled { return (processedCount, false) }
            guard await canContinueOfflineWork(check: canContinueProcessing) else {
                if !Task.isCancelled {
                    await reportAwaitingForeground(completed: index, total: stagedItems.count, onProgress: onProgress)
                    return (processedCount, true)
                }
                return (processedCount, false)
            }
            let outcome = await processStagedQueueEntry(
                StagedQueueEntryContext(item: item, index: index, total: stagedItems.count, settings: settings, allowWebArchive: allowWebArchive),
                onProgress: onProgress
            )
            if Task.isCancelled { return (processedCount, false) }
            if outcome == .paused {
                await reportAwaitingForeground(completed: index, total: stagedItems.count, onProgress: onProgress)
                return (processedCount, true)
            }
            if outcome == .succeeded { processedCount += 1 }
        }
        return (processedCount, false)
    }

    private struct StagedQueueEntryContext: Sendable {
        let item: StagedStoryItem
        let index: Int
        let total: Int
        let settings: DownloadSettings
        let allowWebArchive: Bool
    }

    private func processStagedQueueEntry(
        _ ctx: StagedQueueEntryContext,
        onProgress: (@Sendable (SyncProgress) async -> Void)?
    ) async -> StagedProcessOutcome {
        await onProgress?(SyncProgress(
            phase: .processing, completed: ctx.index, total: ctx.total,
            currentTitle: ctx.item.story.title, storyID: ctx.item.story.id, storyStage: .processing(progress: 0.25)
        ))
        let ticker = Task {
            for step in [0.55, 0.82] {
                try? await Task.sleep(for: .milliseconds(550))
                guard !Task.isCancelled else { return }
                await onProgress?(SyncProgress(
                    phase: .processing, completed: ctx.index, total: ctx.total,
                    currentTitle: ctx.item.story.title, storyID: ctx.item.story.id,
                    storyStage: .processing(progress: step), isStoryStageTickOnly: true
                ))
            }
        }
        let outcome = await processSingleStagedItem(ctx.item, settings: ctx.settings, allowWebArchive: ctx.allowWebArchive)
        ticker.cancel()
        await ticker.value
        if outcome != .paused {
            await onProgress?(SyncProgress(
                phase: .processing, completed: ctx.index + 1, total: ctx.total,
                currentTitle: ctx.item.story.title, storyID: ctx.item.story.id, storyStage: nil
            ))
        }
        return outcome
    }
}

extension OfflineSyncCoordinator {
    func downloadRawStoryForQueue(
        _ story: Story,
        settings: DownloadSettings
    ) async -> QueuedDownloadOutcome {
        guard !Task.isCancelled else {
            return QueuedDownloadOutcome(storyID: story.id, stagedItem: nil, wasImmediate: false, title: story.title)
        }
        try? await repository.ensureStoryExists(story)
        try? await repository.updateOfflineStatus(storyID: story.id, status: .downloading)
        await fetchAndSaveCommentsIfNeeded(for: story, settings: settings)
        if Task.isCancelled { return await abortCancelledRawDownload(story) }

        let primary = await stagePrimaryURLIfNeeded(for: story, settings: settings)
        if Task.isCancelled {
            if primary.hasStaged || primary.immediatePDF {
                let stagedItem = primary.hasStaged
                    ? StagedStoryItem(story: story, hasStagedPrimary: true, stagedEmbeddedLinks: [])
                    : nil
                return QueuedDownloadOutcome(storyID: story.id, stagedItem: stagedItem, wasImmediate: primary.immediatePDF, title: story.title)
            }
            return await abortCancelledRawDownload(story)
        }

        let stagedEmbedded = await downloadRawEmbeddedLinks(for: story, settings: settings)
        if !primary.hasStaged && !primary.immediatePDF && story.url == nil && stagedEmbedded.isEmpty {
            try? await repository.updateOfflineStatus(storyID: story.id, status: .readerCached)
            return QueuedDownloadOutcome(storyID: story.id, stagedItem: nil, wasImmediate: true, title: story.title)
        }

        let item = (primary.hasStaged || !stagedEmbedded.isEmpty)
            ? StagedStoryItem(story: story, hasStagedPrimary: primary.hasStaged, stagedEmbeddedLinks: stagedEmbedded)
            : nil
        return QueuedDownloadOutcome(storyID: story.id, stagedItem: item, wasImmediate: primary.immediatePDF, title: story.title)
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

    private func abortCancelledRawDownload(_ story: Story) async -> QueuedDownloadOutcome {
        try? await fileStore.removeArchive(for: story.id)
        try? await repository.updateOfflineStatus(storyID: story.id, status: .notDownloaded)
        return QueuedDownloadOutcome(storyID: story.id, stagedItem: nil, wasImmediate: false, title: story.title)
    }

    private func stagePrimaryURLIfNeeded(
        for story: Story,
        settings: DownloadSettings
    ) async -> (hasStaged: Bool, immediatePDF: Bool) {
        guard let articleURL = story.url else { return (false, false) }
        do {
            let outcome = try await archiver.fetchRawURL(
                articleURL, storyID: story.id, fallbackTitle: story.title, settings: settings
            )
            switch outcome {
            case .stagedHTML:
                try? await repository.updateOfflineStatus(storyID: story.id, status: .stagedPendingProcessing)
                return (true, false)
            case .immediateArchive(let archive, let status):
                try? await repository.saveArchive(archive, status: status)
                await onStoryArchived?(story, archive)
                return (false, true)
            case .unavailable(let status):
                guard !Task.isCancelled else { return (false, false) }
                _ = try? await repository.updateOfflineStatusIfUnarchived(storyID: story.id, status: status)
                return (false, false)
            }
        } catch {
            if !Task.isCancelled {
                syncLog.error("Failed staging story \(story.id): \(error.localizedDescription, privacy: .public)")
                _ = try? await repository.updateOfflineStatusIfUnarchived(storyID: story.id, status: .failed)
            }
            return (false, false)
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

    enum StagedProcessOutcome {
        case succeeded
        case failed
        case paused
    }

    @discardableResult
    func processSingleStagedItem(
        _ item: StagedStoryItem,
        settings: DownloadSettings,
        allowWebArchive: Bool
    ) async -> StagedProcessOutcome {
        var cachedEmbedded = 0
        for link in item.stagedEmbeddedLinks {
            if Task.isCancelled { return .paused }
            if let (archive, status) = try? await archiver.processStagedArticleOffline(
                storyID: link.syntheticID, settings: settings, allowOnlineWebArchive: false
            ), let archive, status.isAvailableOffline {
                try? await repository.saveEmbeddedLinkArchive(
                    syntheticID: link.syntheticID, url: link.url, archive: archive, status: status
                )
                cachedEmbedded += 1
            }
        }

        if item.hasStagedPrimary {
            if Task.isCancelled { return .paused }
            if !archiver.hasStagedRawPayload(storyID: item.story.id),
               (try? await repository.fetchArchive(storyID: item.story.id)) != nil {
                _ = try? await repository.updateOfflineStatusIfUnarchived(storyID: item.story.id, status: .failed)
                return .succeeded
            }
            await fileStore.beginProtecting(storyID: item.story.id)
            defer { Task { await fileStore.endProtecting(storyID: item.story.id) } }
            if let (archive, status) = try? await archiver.processStagedArticleOffline(
                storyID: item.story.id, settings: settings, allowOnlineWebArchive: allowWebArchive
            ) {
                if status == .stagedPendingProcessing || Task.isCancelled {
                    try? await repository.updateOfflineStatus(storyID: item.story.id, status: .stagedPendingProcessing)
                    return .paused
                }
                if let archive {
                    try? await repository.saveArchive(archive, status: status)
                    await onStoryArchived?(item.story, archive)
                    return .succeeded
                }
            }
            if Task.isCancelled {
                try? await repository.updateOfflineStatus(storyID: item.story.id, status: .stagedPendingProcessing)
                return .paused
            }
            let resolved = (try? await repository.updateOfflineStatusIfUnarchived(storyID: item.story.id, status: .failed)) ?? .failed
            return resolved != .failed && resolved != .commentsOnlyPaywalled ? .succeeded : .failed
        }

        if item.story.url == nil {
            try? await repository.updateOfflineStatus(storyID: item.story.id, status: .readerCached)
            return .succeeded
        }
        return .failed
    }
}
