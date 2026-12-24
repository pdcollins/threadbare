import Foundation
import HNCore
import Network
import OfflineStorage

extension OfflineSyncCoordinator {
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
        let allowWeb = allowOnlineWebArchive ? await isNetworkPermitted(settings: settings) : false
        let total = stagedIDs.count
        var finished = 0
        var paused = false

        for (index, storyID) in stagedIDs.enumerated() {
            if Task.isCancelled { break }
            guard await canContinueOfflineWork(check: canContinueProcessing) else {
                if !Task.isCancelled {
                    paused = true
                    await reportAwaitingForeground(completed: index, total: total, onProgress: onProgress)
                }
                break
            }
            let outcome = await processPendingStagedID(
                PendingStagedRequest(storyID: storyID, index: index, total: total, settings: settings, allowWeb: allowWeb),
                onProgress: onProgress
            )
            if Task.isCancelled { break }
            if outcome == .paused {
                paused = true
                await reportAwaitingForeground(completed: index, total: total, onProgress: onProgress)
                break
            }
            if outcome == .succeeded { finished += 1 }
        }
        guard !Task.isCancelled else { return finished }
        try? await fileStore.enforceStorageBudget(maxBytes: settings.maxStorageBytes, database: database)
        if !paused {
            await onProgress?(SyncProgress(phase: .complete, completed: total, total: total, currentTitle: "Complete"))
        }
        return finished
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
        let (stagedItems, immediateCount) = await downloadPhaseConcurrently(
            queue: queue, settings: settings, onProgress: onProgress
        )
        if Task.isCancelled {
            // Preserve any completed Phase 1 staged downloads on disk (e.g., if iOS expired
            // a background task); explicit user cancellation handles partial cleanup in AppContainer.
            try? await repository.repairStaleDownloadingStatuses(fileStore: fileStore)
            return immediateCount
        }
        let canProcess = !downloadOnly
            ? await canContinueOfflineWork(check: canContinueProcessing)
            : false
        guard canProcess else {
            await reportDownloadOnlyFinish(stagedCount: stagedItems.count, queueCount: queue.count, onProgress: onProgress)
            try? await fileStore.enforceStorageBudget(maxBytes: settings.maxStorageBytes, database: database)
            return immediateCount + stagedItems.count
        }

        let (processedCount, pausedInBackground) = await processPhaseOffline(
            stagedItems: stagedItems, settings: settings,
            canContinueProcessing: canContinueProcessing, onProgress: onProgress
        )
        var extraDrained = 0
        if !Task.isCancelled, !pausedInBackground, await canContinueOfflineWork(check: canContinueProcessing) {
            if !(await fileStore.listStagedStoryIDs()).isEmpty {
                extraDrained = await processAllPendingStagedOffline(
                    settings: settings, allowOnlineWebArchive: true,
                    canContinueProcessing: canContinueProcessing, onProgress: onProgress
                )
            }
        }
        if Task.isCancelled {
            return immediateCount + processedCount + extraDrained
        }
        try? await fileStore.enforceStorageBudget(maxBytes: settings.maxStorageBytes, database: database)
        if !pausedInBackground && extraDrained == 0 {
            await onProgress?(SyncProgress(phase: .complete, completed: queue.count, total: queue.count, currentTitle: "Complete"))
        }
        return immediateCount + processedCount + extraDrained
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

    func runWithStageTicker<T: Sendable>(
        steps: [Double],
        intervalMs: Int,
        makeStage: @escaping @Sendable (Double) -> StorySyncStage,
        onStageChange: (@Sendable (StorySyncStage) async -> Void)?,
        work: @escaping @Sendable () async -> T
    ) async -> T {
        let ticker = Task {
            for step in steps {
                try? await Task.sleep(for: .milliseconds(intervalMs))
                guard !Task.isCancelled else { return }
                await onStageChange?(makeStage(step))
            }
        }
        let result = await work()
        ticker.cancel()
        await ticker.value
        return result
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
        for link in links {
            if Task.isCancelled { return false }
            if let (archive, status) = try? await archiver.processStagedArticleOffline(
                storyID: link.syntheticID, settings: settings, allowOnlineWebArchive: false
            ), let archive, status.isAvailableOffline {
                try? await repository.saveEmbeddedLinkArchive(
                    syntheticID: link.syntheticID, url: link.url, archive: archive, status: status
                )
            }
        }
        return true
    }
}

private extension OfflineSyncCoordinator {
    struct PendingStagedRequest: Sendable {
        let storyID: Int
        let index: Int
        let total: Int
        let settings: DownloadSettings
        let allowWeb: Bool
    }

    func processPendingStagedID(
        _ request: PendingStagedRequest,
        onProgress: (@Sendable (SyncProgress) async -> Void)?
    ) async -> StagedProcessOutcome {
        let storyID = request.storyID
        guard let manifest = await archiver.loadStagedManifest(storyID: storyID) else {
            await archiver.discardStagedManifest(storyID: storyID)
            let resolved = (try? await repository.updateOfflineStatusIfUnarchived(storyID: storyID, status: .failed)) ?? .failed
            return resolved != .failed && resolved != .commentsOnlyPaywalled ? .succeeded : .failed
        }
        let story = try? await repository.fetchStory(id: storyID)
        let displayTitle = story?.title ?? manifest.fallbackTitle
        await onProgress?(SyncProgress(
            phase: .processing, completed: request.index, total: request.total,
            currentTitle: displayTitle, storyID: storyID, storyStage: .processing(progress: 0.25)
        ))
        let ticker = Task {
            for step in [0.55, 0.82] {
                try? await Task.sleep(for: .milliseconds(550))
                guard !Task.isCancelled else { return }
                await onProgress?(SyncProgress(
                    phase: .processing, completed: request.index, total: request.total,
                    currentTitle: displayTitle, storyID: storyID,
                    storyStage: .processing(progress: step), isStoryStageTickOnly: true
                ))
            }
        }
        let result = try? await archiver.processStagedArticleOffline(
            storyID: storyID, settings: request.settings, allowOnlineWebArchive: request.allowWeb
        )
        ticker.cancel()
        await ticker.value

        let outcome = await persistPendingOutcome(result: result, storyID: storyID, story: story, manifest: manifest)
        if outcome != .paused {
            await onProgress?(SyncProgress(
                phase: .processing, completed: request.index + 1, total: request.total,
                currentTitle: displayTitle, storyID: storyID, storyStage: nil
            ))
        }
        return outcome
    }

    func persistPendingOutcome(
        result: (ArchivedArticle?, OfflineStatus)?,
        storyID: Int,
        story: Story?,
        manifest: RawArticleManifest
    ) async -> StagedProcessOutcome {
        if let (archive, status) = result {
            if status == .stagedPendingProcessing { return .paused }
            if let archive {
                if let story {
                    try? await repository.saveArchive(archive, status: status)
                    await onStoryArchived?(story, archive)
                } else {
                    try? await repository.saveEmbeddedLinkArchive(
                        syntheticID: storyID, url: manifest.sourceURL, archive: archive, status: status
                    )
                }
                return .succeeded
            }
        }
        if Task.isCancelled { return .paused }
        await archiver.discardStagedManifest(storyID: storyID)
        let resolved = (try? await repository.updateOfflineStatusIfUnarchived(storyID: storyID, status: .failed)) ?? .failed
        return resolved != .failed && resolved != .commentsOnlyPaywalled ? .succeeded : .failed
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
