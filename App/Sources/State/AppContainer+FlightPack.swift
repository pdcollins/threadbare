@preconcurrency import ActivityKit
import ArticleArchiver
import Foundation
import HNCore
import OfflineStorage
import UIKit

public extension AppContainer {
    /// Immediately starts downloading, sanitizing, and processing posts while the app is open,
    /// submitting an iOS 26+ `BGContinuedProcessingTask` so downloads continue if backgrounded/locked
    /// (with automatic `UIApplication.beginBackgroundTask` fallback if the system declines/delays it).
    func triggerFlightPackDownload(count: Int? = nil) {
        guard activeSyncProgress == nil && !stageAnimator.isBulkCheckingOrBusy else { return }
        predictivePrefetchTask?.cancel()
        predictivePrefetchTask = nil
        let targetCount = count ?? downloadSettings.storiesPerSync
        let runID = UUID()
        activeFlightPackRunID = runID
        activeBatchTrackedStoryIDs = []
        pendingFlightPackToken = runID
        pendingFlightPackCountOverride = targetCount
        activeSyncProgress = SyncProgress(
            phase: .downloading,
            completed: 0,
            total: targetCount,
            currentTitle: "Checking posts..."
        )
        stageAnimator.beginBulkChecking()

        var submittedContinuedTask = false
        if #available(iOS 26.0, *) {
            do {
                try backgroundSync.submitFlightPackTask(title: "Downloading \(targetCount) Posts")
                submittedContinuedTask = true
            } catch {
                submittedContinuedTask = false
            }
        }

        if submittedContinuedTask {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(1_200))
                guard let self, self.pendingFlightPackToken == runID, self.activeFlightPackRunID == runID else { return }
                self.pendingFlightPackToken = nil
                self.startInAppFlightPackFallback(targetCount: targetCount, runID: runID)
            }
        } else {
            pendingFlightPackToken = nil
            startInAppFlightPackFallback(targetCount: targetCount, runID: runID)
        }
    }

    /// Claims an in-progress user-initiated batch download when iOS launches `BGContinuedProcessingTask`.
    func claimPendingFlightPackForBackgroundTask() -> (count: Int, runID: UUID)? {
        guard let token = pendingFlightPackToken,
              activeFlightPackRunID == token,
              let count = pendingFlightPackCountOverride else { return nil }
        pendingFlightPackToken = nil
        return (count, token)
    }

    /// Binds a `BGContinuedProcessingTask`'s Swift `Task` to `AppContainer` ONLY if no fallback task
    /// has already taken ownership of the active run, avoiding overwriting a live fallback task.
    func attachPendingBackgroundFlightPackTask(_ task: Task<Void, Never>) {
        guard activeFlightPackRunID != nil else {
            task.cancel()
            return
        }
        // Only attach if the fallback task hasn't already claimed `activeFlightPackTask`.
        if activeFlightPackTask == nil {
            activeFlightPackTask = task
        }
    }

    func cancelFlightPackDownload() {
        let wasDownloadingPhase: Bool
        if let phase = activeSyncProgress?.phase {
            wasDownloadingPhase = (phase == .downloading)
        } else {
            wasDownloadingPhase = (activeResumeProcessingTask == nil && activeFlightPackTask != nil)
        }
        let taskToCancel = activeFlightPackTask
        let resumeToCancel = activeResumeProcessingTask
        let trackedIDs = activeBatchTrackedStoryIDs
        pendingFlightPackToken = nil
        pendingFlightPackCountOverride = nil
        activeFlightPackRunID = nil
        activeFlightPackTask = nil
        activeResumeProcessingTask = nil
        activeBatchTrackedStoryIDs.removeAll()
        activeSyncProgress = nil
        lastActivityPhaseRank = -1
        lastActivityCompleted = 0
        stageAnimator.resetAll()
        taskToCancel?.cancel()
        resumeToCancel?.cancel()
        Task {
            await syncCoordinator.cancelDeferredUpgrades()
            await activeFlightPackActivity?.end(nil, dismissalPolicy: .immediate)
            activeFlightPackActivity = nil
            if let taskToCancel { await taskToCancel.value }
            if let resumeToCancel { await resumeToCancel.value }
            let cleanedIDs = (try? await repository.cleanupCancelledBatchDownloads(
                storyIDs: trackedIDs,
                fileStore: fileStore,
                preserveStaged: wasDownloadingPhase
            )) ?? []
            for storyID in cleanedIDs {
                ReaderWebViewPool.shared.invalidate(for: storyID, includeLiveWeb: true)
            }
            notifyLibraryChanged()
            scheduleWidgetReload()
            // If the user cancelled during Phase 1 (downloading), finish formatting any posts
            // that had ALREADY finished downloading so completed work isn't left stranded.
            if wasDownloadingPhase, UIApplication.shared.applicationState == .active {
                let remainingStaged = await fileStore.listStagedStoryIDs()
                if !remainingStaged.isEmpty {
                    await resumePendingOfflineProcessing()
                }
            }
        }
    }

    /// Starts downloading & processing a single story in an app-scoped background task that
    /// survives navigating away from the article reader and shows live progress on the feed row.
    func ensureStoryDownloadStarted(_ story: Story, force: Bool = false) {
        if !force && story.offlineStatus.isAvailableOffline { return }
        guard inFlightStoryTasks[story.id] == nil else { return }
        if !force && stageAnimator.currentStage(for: story.id) != nil { return }
        if activeFlightPackRunID != nil && activeBatchTrackedStoryIDs.contains(story.id) { return }

        stageAnimator.reportStage(.downloading(progress: 0.18), for: story.id)
        let storyID = story.id
        inFlightStoryTasks[storyID] = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            var interactiveSettings = await MainActor.run { self.downloadSettings }
            interactiveSettings.wifiOnly = false
            interactiveSettings.respectLowDataMode = false
            interactiveSettings.includeComments = true
            _ = try? await self.syncCoordinator.archiveSingleStory(story, settings: interactiveSettings) { stage in
                await MainActor.run {
                    self.stageAnimator.reportStage(stage, for: storyID)
                }
            }
            await MainActor.run {
                self.inFlightStoryTasks.removeValue(forKey: storyID)
                self.stageAnimator.reportCompleted(for: storyID)
                self.notifyLibraryChanged()
                self.scheduleWidgetReload()
            }
        }
    }

    /// Immediately downloads, extracts, sanitizes, and processes a single story + comments + companion links.
    func archiveStoryImmediately(_ story: Story, force: Bool = false) async {
        ensureStoryDownloadStarted(story, force: force)
        if let task = inFlightStoryTasks[story.id] {
            await task.value
        }
    }
}

extension AppContainer {
    private func startInAppFlightPackFallback(targetCount: Int, runID: UUID) {
        let bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "ThreadbareFlightPack") { [weak self] in
            Task { @MainActor [weak self] in
                if self?.activeFlightPackRunID == runID {
                    self?.activeFlightPackTask?.cancel()
                }
            }
        }
        activeFlightPackTask = Task.detached(priority: .utility) { [weak self] in
            defer {
                if bgTaskID != .invalid {
                    Task { @MainActor in UIApplication.shared.endBackgroundTask(bgTaskID) }
                }
            }
            await self?.runFlightPackDownload(
                interactive: true,
                storyCountOverride: targetCount,
                runID: runID,
                onSystemProgress: nil
            )
        }
    }

    func startFlightPackActivity(
        totalStories: Int,
        usesAI: Bool,
        initialPhase: FlightPackActivityPhase = .downloading
    ) {
        let initialTitle = initialPhase == .processing
            ? "Formatting \(totalStories) downloaded posts..."
            : "Downloading \(totalStories) posts..."
        let initialState = FlightPackActivityAttributes.ContentState(
            phase: initialPhase, completedStories: 0, totalStories: totalStories,
            currentTitle: initialTitle, usesIntelligence: usesAI
        )
        lastActivityKey = ""
        lastActivityPhaseRank = initialPhase == .processing ? 1 : 0
        lastActivityCompleted = 0
        lastActivityUpdateDate = .now
        activeFlightPackActivity = try? Activity.request(
            attributes: FlightPackActivityAttributes(),
            content: .init(state: initialState, staleDate: nil)
        )
    }

    func finishFlightPackActivityAwaitingForeground(remainingCount: Int, usesAI: Bool) async {
        let summary = "\(remainingCount) \(remainingCount == 1 ? "post" : "posts") downloaded · Open Threadbare to format"
        let state = FlightPackActivityAttributes.ContentState(
            phase: .awaitingProcessing,
            completedStories: remainingCount,
            totalStories: max(1, remainingCount),
            currentTitle: summary,
            usesIntelligence: usesAI
        )
        await activeFlightPackActivity?.end(
            .init(state: state, staleDate: nil),
            dismissalPolicy: .after(.now.addingTimeInterval(30))
        )
        activeFlightPackActivity = nil
        lastActivityPhaseRank = -1
        lastActivityCompleted = 0
    }

    func finishFlightPackActivity(syncedCount: Int, usesAI: Bool) async {
        let finalSummary = syncedCount > 0
            ? "\(syncedCount) \(syncedCount == 1 ? "post" : "posts") & comments ready offline"
            : "All posts are already saved offline"
        let finalState = FlightPackActivityAttributes.ContentState(
            phase: .complete, completedStories: max(1, syncedCount), totalStories: max(1, syncedCount),
            currentTitle: finalSummary, usesIntelligence: usesAI
        )
        await activeFlightPackActivity?.end(
            .init(state: finalState, staleDate: nil),
            dismissalPolicy: .after(.now.addingTimeInterval(15))
        )
        activeFlightPackActivity = nil
        lastActivityPhaseRank = -1
        lastActivityCompleted = 0
    }

    private static func phaseRank(for phase: SyncPhase) -> Int {
        switch phase {
        case .downloading: 0
        case .processing: 1
        case .downloadedAwaitingForeground: 2
        case .complete: 3
        }
    }

    func updateFlightPackActivity(progress: SyncProgress) async {
        guard !progress.isStoryStageTickOnly else { return }
        let incomingRank = Self.phaseRank(for: progress.phase)
        if incomingRank < lastActivityPhaseRank { return }
        if incomingRank == lastActivityPhaseRank && progress.completed < lastActivityCompleted { return }

        let key = "\(progress.phase.rawValue):\(progress.completed):\(progress.total)"
        guard key != lastActivityKey else { return }
        let isPhaseChange = incomingRank != lastActivityPhaseRank
        let isFinal = progress.phase == .complete || progress.phase == .downloadedAwaitingForeground || progress.completed >= progress.total
        if !isPhaseChange && !isFinal && Date.now.timeIntervalSince(lastActivityUpdateDate) < 3.0 {
            return
        }
        lastActivityKey = key
        lastActivityPhaseRank = incomingRank
        lastActivityCompleted = isPhaseChange ? progress.completed : max(lastActivityCompleted, progress.completed)
        lastActivityUpdateDate = .now

        let (activityPhase, subtitle) = Self.activityDisplay(for: progress)
        let usesAI = downloadSettings.enableOnDeviceIntelligenceCleaning && intelligenceAvailability.isAvailable
        let updated = FlightPackActivityAttributes.ContentState(
            phase: activityPhase,
            completedStories: progress.completed,
            totalStories: max(1, progress.total),
            currentTitle: subtitle,
            usesIntelligence: usesAI
        )
        await activeFlightPackActivity?.update(.init(state: updated, staleDate: nil))
    }

    private static func activityDisplay(for progress: SyncProgress) -> (FlightPackActivityPhase, String) {
        switch progress.phase {
        case .downloading: return (.downloading, progress.currentTitle)
        case .processing: return (.processing, progress.currentTitle)
        case .downloadedAwaitingForeground: return (.awaitingProcessing, progress.currentTitle)
        case .complete:
            let subtitle = progress.total > 0
                ? "\(progress.total) \(progress.total == 1 ? "post" : "posts") & comments ready offline"
                : "All posts are already saved offline"
            return (.complete, subtitle)
        }
    }

    func applySyncProgress(_ progress: SyncProgress) {
        if progress.phase == .complete || progress.phase == .downloadedAwaitingForeground {
            activeSyncProgress = nil
            finishStageAnimator(paused: progress.phase == .downloadedAwaitingForeground)
            scheduleLibraryRefresh()
            return
        }
        if let queuedIDs = progress.queuedStoryIDs {
            applyQueuedStoryStages(queuedIDs)
            return
        }
        if let sid = progress.storyID {
            if let stage = progress.storyStage {
                stageAnimator.reportStage(stage, for: sid)
            } else {
                stageAnimator.reportCompleted(for: sid)
                scheduleLibraryRefresh()
            }
        }
        guard !progress.isStoryStageTickOnly else { return }
        advanceBulkSyncProgress(progress)
    }

    private func applyQueuedStoryStages(_ queuedIDs: [Int]) {
        stageAnimator.transitionBulkCheckingToActiveDownload()
        stageAnimator.reportStage(.downloading(progress: 0.12), for: StoryStageAnimator.bulkTrackID)
        for storyID in queuedIDs where stageAnimator.currentStage(for: storyID) == nil {
            stageAnimator.reportStage(.downloading(progress: 0.18), for: storyID)
        }
    }

    private func advanceBulkSyncProgress(_ progress: SyncProgress) {
        let currentRank = activeSyncProgress.map { Self.phaseRank(for: $0.phase) } ?? -1
        let incomingRank = Self.phaseRank(for: progress.phase)
        guard incomingRank >= currentRank else { return }
        let isAdvancing = incomingRank > currentRank || progress.completed >= (activeSyncProgress?.completed ?? 0)
        guard isAdvancing else { return }
        activeSyncProgress = progress
        let fraction = max(0.12, Double(progress.completed) / Double(max(1, progress.total)))
        let bulkStage: StorySyncStage = progress.phase == .processing
            ? .processing(progress: fraction)
            : .downloading(progress: fraction)
        stageAnimator.reportStage(bulkStage, for: StoryStageAnimator.bulkTrackID)
    }
}
