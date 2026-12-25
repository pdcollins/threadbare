import Foundation
import HNCore
import OfflineStorage

struct Phase2BatchResult: Sendable {
    let processedCount: Int
    let pausedForBackground: Bool
    let deferredUpgrades: [DeferredUpgradeItem]
    let indexedEntries: [(Story, ArchivedArticle)]
}

struct StreamedPhase2Summary: Sendable {
    var completedPrimaryIDs: Set<Int> = []
    var deferredUpgrades: [DeferredUpgradeItem] = []
    var indexedEntries: [(Story, ArchivedArticle)] = []
}

private struct PrimaryWorkerOutcome: Sendable {
    let storyID: Int
    let title: String
    let outcome: OfflineSyncCoordinator.StagedProcessOutcome
    let indexed: (Story, ArchivedArticle)?
    let deferredUpgrade: DeferredUpgradeItem?
}

extension OfflineSyncCoordinator {
    /// **Phase 2a (Pipelined Offline Clean Reader):** Processes remaining staged primary stories first
    /// across up to 2 concurrent workers in feed rank order, then finishes embedded companion links last.
    func processPhaseOffline(
        stagedItems: [StagedStoryItem],
        settings: DownloadSettings,
        allowWebArchive: Bool,
        canContinueProcessing: (@Sendable () async -> Bool)? = nil,
        onProgress: (@Sendable (SyncProgress) async -> Void)?
    ) async -> Phase2BatchResult {
        guard !stagedItems.isEmpty else {
            return Phase2BatchResult(processedCount: 0, pausedForBackground: false, deferredUpgrades: [], indexedEntries: [])
        }
        let orderedPrimary = stagedItems
            .filter { $0.hasStagedPrimary || $0.story.url == nil }
            .sorted { $0.queueIndex < $1.queueIndex }
        let allEmbeddedLinks = stagedItems
            .sorted { $0.queueIndex < $1.queueIndex }
            .flatMap(\.stagedEmbeddedLinks)

        let batch = await runPrimaryPipeline(
            orderedPrimary: orderedPrimary,
            settings: settings,
            allowWebArchive: allowWebArchive,
            canContinueProcessing: canContinueProcessing,
            onProgress: onProgress
        )
        if batch.pausedForBackground && !Task.isCancelled {
            await reportAwaitingForeground(
                completed: batch.completedCount,
                total: max(1, orderedPrimary.count),
                onProgress: onProgress
            )
            return batch.asBatchResult
        }
        if !allEmbeddedLinks.isEmpty, !Task.isCancelled, await canContinueOfflineWork(check: canContinueProcessing) {
            _ = await processStagedEmbeddedLinks(allEmbeddedLinks, settings: settings)
        }
        return batch.asBatchResult
    }

    /// Streams Phase 2a Clean Reader formatting concurrently behind Phase 1 downloads when foregrounded,
    /// without blocking network download slots or altering Phase 1's monotonic batch progress phase.
    func consumeStreamedStagedItems(
        stream: AsyncStream<StagedStoryItem>,
        ctx: DownloadPhaseContext
    ) async -> StreamedPhase2Summary {
        var summary = StreamedPhase2Summary()
        await withTaskGroup(of: PrimaryWorkerOutcome.self) { group in
            var inFlight = 0
            for await item in stream {
                if Task.isCancelled { break }
                guard await canContinueOfflineWork(check: ctx.canContinueProcessing) else { break }
                while inFlight >= Self.maxPhase2Workers, let finished = await group.next() {
                    inFlight -= 1
                    await recordStreamedOutcome(finished, total: ctx.queue.count, summary: &summary, onProgress: ctx.onProgress)
                }
                guard !Task.isCancelled, await canContinueOfflineWork(check: ctx.canContinueProcessing) else { break }
                inFlight += 1
                await ctx.onProgress?(SyncProgress(
                    phase: .downloading, completed: 0, total: ctx.queue.count,
                    currentTitle: item.story.title, storyID: item.story.id,
                    storyStage: .processing(progress: 0.85), isStoryStageTickOnly: true
                ))
                group.addTask {
                    await self.runPrimaryWorker(item: item, settings: ctx.settings, allowWebArchive: ctx.allowWebArchive)
                }
            }
            while let finished = await group.next() {
                await recordStreamedOutcome(finished, total: ctx.queue.count, summary: &summary, onProgress: ctx.onProgress)
            }
        }
        return summary
    }

    private struct PrimaryPipelineState {
        var processedCount = 0
        var completedCount = 0
        var pausedForBackground = false
        var deferredUpgrades: [DeferredUpgradeItem] = []
        var indexedEntries: [(Story, ArchivedArticle)] = []

        var asBatchResult: Phase2BatchResult {
            Phase2BatchResult(
                processedCount: processedCount,
                pausedForBackground: pausedForBackground,
                deferredUpgrades: deferredUpgrades,
                indexedEntries: indexedEntries
            )
        }
    }

    private func runPrimaryPipeline(
        orderedPrimary: [StagedStoryItem],
        settings: DownloadSettings,
        allowWebArchive: Bool,
        canContinueProcessing: (@Sendable () async -> Bool)?,
        onProgress: (@Sendable (SyncProgress) async -> Void)?
    ) async -> PrimaryPipelineState {
        var state = PrimaryPipelineState()
        guard !orderedPrimary.isEmpty else { return state }
        let total = orderedPrimary.count

        await withTaskGroup(of: PrimaryWorkerOutcome.self) { group in
            var iterator = orderedPrimary.makeIterator()
            for _ in 0..<Self.maxPhase2Workers {
                let started = await enqueueNextPrimary(
                    iterator: &iterator,
                    completed: state.completedCount,
                    total: total,
                    settings: settings,
                    allowWebArchive: allowWebArchive,
                    canContinue: canContinueProcessing,
                    isTickOnly: false,
                    onProgress: onProgress,
                    group: &group
                )
                if started == .paused { state.pausedForBackground = true; break }
                if started == .exhausted { break }
            }

            while let result = await group.next() {
                if Task.isCancelled { group.cancelAll(); break }
                if result.outcome == .paused { state.pausedForBackground = true; group.cancelAll(); break }
                recordPrimaryCompletion(result, state: &state)
                await onProgress?(SyncProgress(
                    phase: .processing, completed: state.completedCount, total: total,
                    currentTitle: result.title, storyID: result.storyID, storyStage: nil
                ))
                let started = await enqueueNextPrimary(
                    iterator: &iterator,
                    completed: state.completedCount,
                    total: total,
                    settings: settings,
                    allowWebArchive: allowWebArchive,
                    canContinue: canContinueProcessing,
                    isTickOnly: true,
                    onProgress: onProgress,
                    group: &group
                )
                if started == .paused { state.pausedForBackground = true; group.cancelAll(); break }
            }
        }
        return state
    }

    private enum EnqueueResult { case started, exhausted, paused }

    // swiftlint:disable:next function_parameter_count
    private func enqueueNextPrimary(
        iterator: inout IndexingIterator<[StagedStoryItem]>,
        completed: Int,
        total: Int,
        settings: DownloadSettings,
        allowWebArchive: Bool,
        canContinue: (@Sendable () async -> Bool)?,
        isTickOnly: Bool,
        onProgress: (@Sendable (SyncProgress) async -> Void)?,
        group: inout TaskGroup<PrimaryWorkerOutcome>
    ) async -> EnqueueResult {
        guard !Task.isCancelled else { return .exhausted }
        guard await canContinueOfflineWork(check: canContinue) else { return .paused }
        guard let next = iterator.next() else { return .exhausted }
        await onProgress?(SyncProgress(
            phase: .processing, completed: completed, total: total,
            currentTitle: next.story.title, storyID: next.story.id,
            storyStage: .processing(progress: 0.85), isStoryStageTickOnly: isTickOnly
        ))
        group.addTask {
            await self.runPrimaryWorker(item: next, settings: settings, allowWebArchive: allowWebArchive)
        }
        return .started
    }

    private func recordPrimaryCompletion(_ result: PrimaryWorkerOutcome, state: inout PrimaryPipelineState) {
        state.completedCount += 1
        if result.outcome == .succeeded { state.processedCount += 1 }
        if let pair = result.indexed { state.indexedEntries.append(pair) }
        if let upgrade = result.deferredUpgrade { state.deferredUpgrades.append(upgrade) }
    }

    private func runPrimaryWorker(
        item: StagedStoryItem,
        settings: DownloadSettings,
        allowWebArchive: Bool
    ) async -> PrimaryWorkerOutcome {
        let primary = await processPrimaryStagedItem(item, settings: settings, allowWebArchive: allowWebArchive)
        return PrimaryWorkerOutcome(
            storyID: item.story.id,
            title: item.story.title,
            outcome: primary.outcome,
            indexed: primary.indexed,
            deferredUpgrade: primary.deferredUpgrade
        )
    }

    private func recordStreamedOutcome(
        _ result: PrimaryWorkerOutcome,
        total: Int,
        summary: inout StreamedPhase2Summary,
        onProgress: (@Sendable (SyncProgress) async -> Void)?
    ) async {
        guard result.outcome != .paused else { return }
        summary.completedPrimaryIDs.insert(result.storyID)
        if let pair = result.indexed { summary.indexedEntries.append(pair) }
        if let upgrade = result.deferredUpgrade { summary.deferredUpgrades.append(upgrade) }
        await onProgress?(SyncProgress(
            phase: .downloading, completed: 0, total: total,
            currentTitle: result.title, storyID: result.storyID,
            storyStage: nil, isStoryStageTickOnly: true
        ))
    }
}
