import Foundation
import HNCore
import Network
import OfflineStorage

extension OfflineSyncCoordinator {
    /// Finishes processing any leftover `raw_manifest.json` files on disk (e.g., downloaded in the background
    /// or paused when switching apps), sorted by user priority (bookmarked → primary feed rank → embedded links),
    /// pipelined across concurrent workers, and deferring WebArchive/AI upgrades to Phase 2b.
    @discardableResult
    public func processAllPendingStagedOffline(
        settings: DownloadSettings,
        allowOnlineWebArchive: Bool = false,
        enforceStorageAfter: Bool = true,
        canContinueProcessing: (@Sendable () async -> Bool)? = nil,
        onProgress: (@Sendable (SyncProgress) async -> Void)? = nil
    ) async -> Int {
        let rawStagedIDs = await fileStore.listStagedStoryIDs()
        guard !rawStagedIDs.isEmpty else { return 0 }
        let stagedIDs = await repository.fetchStagedProcessingOrder(for: rawStagedIDs)
        let allowWeb = allowOnlineWebArchive ? await isNetworkPermitted(settings: settings) : false

        let summary = await runPendingStagedPipeline(
            stagedIDs: stagedIDs,
            settings: settings,
            allowWeb: allowWeb,
            canContinueProcessing: canContinueProcessing,
            onProgress: onProgress
        )
        notifyIndexedEntries(summary.indexedEntries)
        guard !Task.isCancelled else { return summary.finished }

        if summary.paused {
            await reportAwaitingForeground(completed: summary.completed, total: stagedIDs.count, onProgress: onProgress)
        } else {
            await onProgress?(SyncProgress(phase: .complete, completed: stagedIDs.count, total: stagedIDs.count, currentTitle: "Complete"))
            if !summary.deferredUpgrades.isEmpty {
                enqueueDeferredUpgrades(summary.deferredUpgrades, settings: settings, canContinueProcessing: canContinueProcessing)
            }
        }
        if enforceStorageAfter {
            scheduleStorageBudgetEnforcement(maxBytes: settings.maxStorageBytes)
        }
        return summary.finished
    }

    func drainStagedIfPermitted(
        settings: DownloadSettings,
        downloadOnly: Bool,
        allowOnlineWebArchive: Bool,
        canContinueProcessing: (@Sendable () async -> Bool)?,
        onProgress: (@Sendable (SyncProgress) async -> Void)?
    ) async -> Int {
        guard !downloadOnly, await canContinueOfflineWork(check: canContinueProcessing) else { return 0 }
        return await processAllPendingStagedOffline(
            settings: settings,
            allowOnlineWebArchive: allowOnlineWebArchive,
            enforceStorageAfter: true,
            canContinueProcessing: canContinueProcessing,
            onProgress: onProgress
        )
    }

    func runBulkDownloadAndProcess(
        queue: [Story],
        settings: DownloadSettings,
        downloadOnly: Bool,
        canContinueProcessing: (@Sendable () async -> Bool)?,
        onProgress: (@Sendable (SyncProgress) async -> Void)?
    ) async -> Int {
        let allowWebArchive = await isNetworkPermitted(settings: settings)
        let phase1 = await downloadPhaseConcurrently(DownloadPhaseContext(
            queue: queue, settings: settings, downloadOnly: downloadOnly, allowWebArchive: allowWebArchive,
            canContinueProcessing: canContinueProcessing, onProgress: onProgress
        ))
        notifyIndexedEntries(phase1.indexedEntries)

        if Task.isCancelled {
            try? await repository.repairStaleDownloadingStatuses(fileStore: fileStore)
            return phase1.immediateCount + phase1.streamedProcessedCount
        }
        guard !downloadOnly, await canContinueOfflineWork(check: canContinueProcessing) else {
            await reportDownloadOnlyFinish(
                stagedCount: phase1.remainingStagedItems.count, queueCount: queue.count, onProgress: onProgress
            )
            scheduleStorageBudgetEnforcement(maxBytes: settings.maxStorageBytes)
            return phase1.immediateCount + phase1.streamedProcessedCount + phase1.remainingStagedItems.count
        }
        return await finishBulkPhase2AndUpgrades(
            phase1: phase1, queueCount: queue.count, settings: settings, allowWebArchive: allowWebArchive,
            canContinueProcessing: canContinueProcessing, onProgress: onProgress
        )
    }

    // swiftlint:disable:next function_parameter_count
    private func finishBulkPhase2AndUpgrades(
        phase1: DownloadPhaseResult,
        queueCount: Int,
        settings: DownloadSettings,
        allowWebArchive: Bool,
        canContinueProcessing: (@Sendable () async -> Bool)?,
        onProgress: (@Sendable (SyncProgress) async -> Void)?
    ) async -> Int {
        let phase2 = await processPhaseOffline(
            stagedItems: phase1.remainingStagedItems, settings: settings, allowWebArchive: allowWebArchive,
            canContinueProcessing: canContinueProcessing, onProgress: onProgress
        )
        notifyIndexedEntries(phase2.indexedEntries)

        var extraDrained = 0
        if !Task.isCancelled, !phase2.pausedForBackground, await canContinueOfflineWork(check: canContinueProcessing),
           !(await fileStore.listStagedStoryIDs()).isEmpty {
            extraDrained = await processAllPendingStagedOffline(
                settings: settings, allowOnlineWebArchive: allowWebArchive, enforceStorageAfter: false,
                canContinueProcessing: canContinueProcessing, onProgress: onProgress
            )
        }
        if Task.isCancelled {
            return phase1.immediateCount + phase1.streamedProcessedCount + phase2.processedCount + extraDrained
        }
        if !phase2.pausedForBackground && extraDrained == 0 {
            await onProgress?(SyncProgress(phase: .complete, completed: queueCount, total: queueCount, currentTitle: "Complete"))
        }
        let allUpgrades = phase1.deferredUpgrades + phase2.deferredUpgrades
        if !phase2.pausedForBackground && !allUpgrades.isEmpty {
            enqueueDeferredUpgrades(allUpgrades, settings: settings, canContinueProcessing: canContinueProcessing)
        }
        scheduleStorageBudgetEnforcement(maxBytes: settings.maxStorageBytes)
        return phase1.immediateCount + phase1.streamedProcessedCount + phase2.processedCount + extraDrained
    }

    func canContinueOfflineWork(check: (@Sendable () async -> Bool)?) async -> Bool {
        if Task.isCancelled { return false }
        if let check { return await check() }
        return true
    }

    func reportAwaitingForeground(
        completed: Int,
        total: Int,
        onProgress: (@Sendable (SyncProgress) async -> Void)?
    ) async {
        let remaining = max(1, total - completed)
        await onProgress?(SyncProgress(
            phase: .downloadedAwaitingForeground,
            completed: completed,
            total: total,
            currentTitle: "\(remaining) \(remaining == 1 ? "post" : "posts") ready to format when reopened"
        ))
    }

    func isNetworkPermitted(settings: DownloadSettings) async -> Bool {
        let snapshot = await currentNetworkSnapshot()
        guard snapshot.isSatisfied else { return false }
        if settings.wifiOnly && snapshot.isExpensive { return false }
        if settings.respectLowDataMode && snapshot.isConstrained { return false }
        return true
    }

    func processStagedEmbeddedLinks(
        _ links: [(syntheticID: Int, url: URL)],
        settings: DownloadSettings
    ) async -> Bool {
        await withTaskGroup(of: Void.self) { group in
            var iterator = links.makeIterator()
            for _ in 0..<Self.maxPhase2Workers {
                guard !Task.isCancelled, let link = iterator.next() else { break }
                group.addTask { await self.processSingleEmbeddedLink(link, settings: settings) }
            }
            while await group.next() != nil {
                if Task.isCancelled { group.cancelAll(); break }
                if let link = iterator.next() {
                    group.addTask { await self.processSingleEmbeddedLink(link, settings: settings) }
                }
            }
        }
        return !Task.isCancelled
    }

    private func processSingleEmbeddedLink(
        _ link: (syntheticID: Int, url: URL),
        settings: DownloadSettings
    ) async {
        if Task.isCancelled { return }
        if let result = try? await archiver.processStagedArticleFastOffline(
            storyID: link.syntheticID, settings: settings, allowOnlineWebArchive: false, deferUpgrades: true
        ), let archive = result.archive, result.status.isAvailableOffline {
            try? await repository.saveEmbeddedLinkArchive(
                syntheticID: link.syntheticID, url: link.url, archive: archive, status: result.status
            )
        }
    }
}

private struct PendingPipelineSummary {
    var finished = 0
    var completed = 0
    var paused = false
    var deferredUpgrades: [DeferredUpgradeItem] = []
    var indexedEntries: [(Story, ArchivedArticle)] = []
}

private struct PendingWorkerOutcome: Sendable {
    let storyID: Int
    let displayTitle: String
    let outcome: OfflineSyncCoordinator.StagedProcessOutcome
    let indexed: (Story, ArchivedArticle)?
    let deferredUpgrade: DeferredUpgradeItem?
}

private extension OfflineSyncCoordinator {
    func runPendingStagedPipeline(
        stagedIDs: [Int],
        settings: DownloadSettings,
        allowWeb: Bool,
        canContinueProcessing: (@Sendable () async -> Bool)?,
        onProgress: (@Sendable (SyncProgress) async -> Void)?
    ) async -> PendingPipelineSummary {
        var summary = PendingPipelineSummary()
        let total = stagedIDs.count

        await withTaskGroup(of: PendingWorkerOutcome.self) { group in
            var iterator = stagedIDs.makeIterator()
            for _ in 0..<Self.maxPhase2Workers {
                guard !Task.isCancelled else { break }
                guard await canContinueOfflineWork(check: canContinueProcessing) else { summary.paused = true; break }
                guard let nextID = iterator.next() else { break }
                await onProgress?(SyncProgress(
                    phase: .processing, completed: summary.completed, total: total,
                    currentTitle: "Formatting...", storyID: nextID,
                    storyStage: .processing(progress: 0.85), isStoryStageTickOnly: true
                ))
                group.addTask {
                    await self.processPendingStagedID(
                        storyID: nextID, total: total, settings: settings, allowWeb: allowWeb
                    )
                }
            }
            while let result = await group.next() {
                if Task.isCancelled { group.cancelAll(); break }
                if result.outcome == .paused { summary.paused = true; group.cancelAll(); break }
                recordPendingCompletion(result, summary: &summary)
                await onProgress?(SyncProgress(
                    phase: .processing, completed: summary.completed, total: total,
                    currentTitle: result.displayTitle, storyID: result.storyID, storyStage: nil
                ))
                guard await canContinueOfflineWork(check: canContinueProcessing) else {
                    summary.paused = true; group.cancelAll(); break
                }
                if let nextID = iterator.next() {
                    await onProgress?(SyncProgress(
                        phase: .processing, completed: summary.completed, total: total,
                        currentTitle: "Formatting...", storyID: nextID,
                        storyStage: .processing(progress: 0.85), isStoryStageTickOnly: true
                    ))
                    group.addTask {
                        await self.processPendingStagedID(
                            storyID: nextID, total: total, settings: settings, allowWeb: allowWeb
                        )
                    }
                }
            }
        }
        return summary
    }

    private func recordPendingCompletion(_ result: PendingWorkerOutcome, summary: inout PendingPipelineSummary) {
        summary.completed += 1
        if result.outcome == .succeeded { summary.finished += 1 }
        if let pair = result.indexed { summary.indexedEntries.append(pair) }
        if let upgrade = result.deferredUpgrade { summary.deferredUpgrades.append(upgrade) }
    }

    func processPendingStagedID(
        storyID: Int,
        total: Int,
        settings: DownloadSettings,
        allowWeb: Bool
    ) async -> PendingWorkerOutcome {
        guard let manifest = await archiver.loadStagedManifest(storyID: storyID) else {
            await archiver.discardStagedManifest(storyID: storyID)
            let resolved = (try? await repository.updateOfflineStatusIfUnarchived(storyID: storyID, status: .failed)) ?? .failed
            let outcome: StagedProcessOutcome = resolved != .failed && resolved != .commentsOnlyPaywalled ? .succeeded : .failed
            return PendingWorkerOutcome(storyID: storyID, displayTitle: "Article", outcome: outcome, indexed: nil, deferredUpgrade: nil)
        }
        let story = try? await repository.fetchStory(id: storyID)
        let displayTitle = story?.title ?? manifest.fallbackTitle

        let result = try? await archiver.processStagedArticleFastOffline(
            storyID: storyID, settings: settings, preloadedManifest: manifest,
            allowOnlineWebArchive: allowWeb, deferUpgrades: true
        )
        return await persistPendingOutcome(
            result: result, storyID: storyID, displayTitle: displayTitle, story: story, manifest: manifest
        )
    }

    func persistPendingOutcome(
        result: StagedProcessingResult?,
        storyID: Int,
        displayTitle: String,
        story: Story?,
        manifest: RawArticleManifest
    ) async -> PendingWorkerOutcome {
        if let result {
            if result.status == .stagedPendingProcessing {
                return PendingWorkerOutcome(storyID: storyID, displayTitle: displayTitle, outcome: .paused, indexed: nil, deferredUpgrade: nil)
            }
            if let archive = result.archive {
                var indexedPair: (Story, ArchivedArticle)?
                if let story {
                    try? await repository.saveArchive(archive, status: result.status)
                    indexedPair = (story, archive)
                } else {
                    try? await repository.saveEmbeddedLinkArchive(
                        syntheticID: storyID, url: manifest.sourceURL, archive: archive, status: result.status
                    )
                }
                let upgrade: DeferredUpgradeItem? = (result.needsWebArchiveUpgrade || result.needsIntelligencePolish)
                    ? DeferredUpgradeItem(
                        story: story, storyID: storyID, sourceURL: archive.sourceURL,
                        currentWebPath: archive.webArchivePath, hasReaderHTML: archive.readerHTMLPath != nil,
                        needsWebArchive: result.needsWebArchiveUpgrade, needsIntelligence: result.needsIntelligencePolish
                    )
                    : nil
                return PendingWorkerOutcome(
                    storyID: storyID, displayTitle: displayTitle, outcome: .succeeded,
                    indexed: indexedPair, deferredUpgrade: upgrade
                )
            }
        }
        if Task.isCancelled {
            return PendingWorkerOutcome(storyID: storyID, displayTitle: displayTitle, outcome: .paused, indexed: nil, deferredUpgrade: nil)
        }
        await archiver.discardStagedManifest(storyID: storyID)
        let resolved = (try? await repository.updateOfflineStatusIfUnarchived(storyID: storyID, status: .failed)) ?? .failed
        let outcome: StagedProcessOutcome = resolved != .failed && resolved != .commentsOnlyPaywalled ? .succeeded : .failed
        return PendingWorkerOutcome(storyID: storyID, displayTitle: displayTitle, outcome: outcome, indexed: nil, deferredUpgrade: nil)
    }

    func reportDownloadOnlyFinish(
        stagedCount: Int,
        queueCount: Int,
        onProgress: (@Sendable (SyncProgress) async -> Void)?
    ) async {
        if stagedCount > 0 {
            await onProgress?(SyncProgress(
                phase: .downloadedAwaitingForeground,
                completed: stagedCount,
                total: stagedCount,
                currentTitle: "\(stagedCount) \(stagedCount == 1 ? "post" : "posts") downloaded · Open Threadbare to format"
            ))
        } else {
            await onProgress?(SyncProgress(phase: .complete, completed: queueCount, total: queueCount, currentTitle: "Complete"))
        }
    }

    func currentNetworkSnapshot() async -> NetworkSnapshot {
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
