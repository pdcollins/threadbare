@preconcurrency import ActivityKit
import ArticleArchiver
import AudioReader
import Foundation
import HNCore
import OfflineStorage
import UIKit

public extension AppContainer {
    /// Plays an article immediately if cached (or self-text), otherwise opens the audio player
    /// with a loading ring, downloads & processes the full article, and autoplays once ready.
    func startListening(to story: Story) {
        let dir = fileStore.storyDirectoryURL(for: story.id)
        if let cached = repository.fetchArchiveSync(storyID: story.id) {
            audioReader.playNow(
                storyID: story.id,
                storyTitle: story.title,
                plainText: cached.plainText,
                sourceDomain: story.domain,
                artworkDirectory: dir
            )
            return
        }
        if let selfText = story.textHTML, !selfText.isEmpty, story.url == nil {
            audioReader.playNow(
                storyID: story.id,
                storyTitle: story.title,
                plainText: selfText,
                sourceDomain: story.domain,
                artworkDirectory: dir
            )
            return
        }
        if !isOnline {
            audioReader.showPlaybackNotice("Download this post while online to listen offline.")
            return
        }
        let statusText = stageAnimator.currentStage(for: story.id) != nil ? "Processing..." : "Downloading..."
        audioReader.prepareAndPlay(
            storyID: story.id,
            storyTitle: story.title,
            sourceDomain: story.domain,
            artworkDirectory: dir,
            statusText: statusText
        ) { [weak self] in
            guard let self else { return nil }
            await self.archiveStoryImmediately(story)
            let fetched = try? await self.repository.fetchArchive(storyID: story.id)
            if let text = fetched?.plainText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
            if let selfText = story.textHTML, !selfText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return selfText
            }
            return nil
        }
    }

    /// Enqueues an article for listening, showing a live loading entry in Up Next while downloading/processing if uncached.
    func enqueueForListening(_ story: Story) {
        let dir = fileStore.storyDirectoryURL(for: story.id)
        if let cached = repository.fetchArchiveSync(storyID: story.id) {
            audioReader.enqueue(
                storyID: story.id,
                storyTitle: story.title,
                plainText: cached.plainText,
                sourceDomain: story.domain,
                artworkDirectory: dir
            )
            return
        }
        if let selfText = story.textHTML, !selfText.isEmpty, story.url == nil {
            audioReader.enqueue(
                storyID: story.id,
                storyTitle: story.title,
                plainText: selfText,
                sourceDomain: story.domain,
                artworkDirectory: dir
            )
            return
        }
        if !isOnline {
            audioReader.showPlaybackNotice("Download this post while online to queue offline audio.")
            return
        }
        let initialStatus = stageAnimator.currentStage(for: story.id) != nil ? "Processing..." : "Downloading..."
        let placeholderID = audioReader.enqueueLoadingPlaceholder(
            storyID: story.id,
            storyTitle: story.title,
            sourceDomain: story.domain,
            artworkDirectory: dir,
            status: initialStatus
        )
        Task(priority: .utility) { [weak self] in
            await self?.downloadAndCompleteQueuedStory(story, placeholderID: placeholderID, dir: dir)
        }
    }

    private func downloadAndCompleteQueuedStory(_ story: Story, placeholderID: UUID, dir: URL) async {
        if story.url != nil {
            let storyTask = await MainActor.run { () -> Task<Void, Never> in
                if let existing = self.inFlightStoryTasks[story.id] {
                    return existing
                }
                var interactiveSettings = self.downloadSettings
                interactiveSettings.wifiOnly = false
                interactiveSettings.respectLowDataMode = false
                interactiveSettings.includeComments = true
                let task = Task.detached(priority: .utility) { [weak self] in
                    guard let self else { return }
                    _ = try? await self.syncCoordinator.archiveSingleStory(story, settings: interactiveSettings) { stage in
                        await MainActor.run {
                            self.stageAnimator.reportStage(stage, for: story.id)
                            let label = (stage == .downloadedPendingProcessing || { if case .processing = stage { return true }; return false }())
                                ? "Processing..."
                                : "Downloading..."
                            self.audioReader.updateQueuedItemStatus(id: placeholderID, status: label)
                        }
                    }
                    await MainActor.run {
                        self.inFlightStoryTasks.removeValue(forKey: story.id)
                        self.stageAnimator.reportCompleted(for: story.id)
                        self.scheduleLibraryRefresh()
                    }
                }
                self.inFlightStoryTasks[story.id] = task
                return task
            }
            await storyTask.value
        }
        let fetched = try? await repository.fetchArchive(storyID: story.id)
        let resolvedText = fetched?.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackSelf = story.textHTML?.trimmingCharacters(in: .whitespacesAndNewlines)
        await MainActor.run {
            if let text = (resolvedText?.isEmpty == false ? resolvedText : (fallbackSelf?.isEmpty == false ? fallbackSelf : nil)) {
                self.audioReader.completeQueuedItem(id: placeholderID, plainText: text, artworkDirectory: dir)
            } else {
                self.audioReader.removeQueueItem(id: placeholderID)
                self.audioReader.showPlaybackNotice("Couldn't download \"\(story.title)\" for audio queue.")
            }
        }
    }

    /// Predictively queues the next uncached unread story (e.g. #11 when reading #1 of Top 10)
    /// whenever the user is actively reading and no other downloads are running.
    func schedulePredictivePrefetch(afterReading story: Story) {
        guard downloadSettings.enablePredictivePrefetch,
              activeSyncProgress == nil,
              !stageAnimator.hasActiveStages else { return }

        predictivePrefetchTask?.cancel()
        let feed = activeFeed
        predictivePrefetchTask = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(1_200))
            guard !Task.isCancelled, let self else { return }
            let canProceed = await MainActor.run {
                self.activeSyncProgress == nil && !self.stageAnimator.hasActiveStages
            }
            guard canProceed else { return }

            let settings = await MainActor.run { self.downloadSettings }
            guard let nextStory = await self.syncCoordinator.nextPredictiveStoryToPrefetch(
                in: feed,
                settings: settings
            ) else { return }
            let prefetchStoryTask: Task<Void, Never>? = await MainActor.run {
                guard !Task.isCancelled,
                      self.activeSyncProgress == nil,
                      self.stageAnimator.currentStage(for: nextStory.id) == nil,
                      self.inFlightStoryTasks[nextStory.id] == nil,
                      !(self.activeFlightPackRunID != nil && self.activeBatchTrackedStoryIDs.contains(nextStory.id)) else {
                    return nil
                }
                self.stageAnimator.reportStage(.downloading(progress: 0.25), for: nextStory.id)
                let task = Task.detached(priority: .utility) { [weak self] in
                    guard let self else { return }
                    _ = try? await self.syncCoordinator.archiveSingleStory(nextStory, settings: settings) { stage in
                        await MainActor.run {
                            self.stageAnimator.reportStage(stage, for: nextStory.id)
                        }
                    }
                    await MainActor.run {
                        self.inFlightStoryTasks.removeValue(forKey: nextStory.id)
                        self.stageAnimator.reportCompleted(for: nextStory.id)
                        self.scheduleLibraryRefresh()
                    }
                }
                self.inFlightStoryTasks[nextStory.id] = task
                return task
            }
            if let prefetchStoryTask {
                await prefetchStoryTask.value
            }
        }
    }

    /// Runs on-device Apple Intelligence processing on an already-cached article 100% offline.
    func polishCachedArticleOffline(storyID: Int) async -> ArchivedArticle? {
        guard let existing = try? await repository.fetchArchive(storyID: storyID),
              let polished = try? await archiver.enhanceCachedArchiveOffline(
                  existing,
                  filterImages: downloadSettings.enableIntelligenceImageFiltering
              ) else {
            return nil
        }
        try? await repository.saveArchive(polished, status: .readerCached)
        notifyLibraryChanged()
        return polished
    }

    /// Runs scheduled background archive sync (Phase 1 raw downloads only so iOS background tasks
    /// never hang on WebKit/Apple Intelligence; Phase 2 formats offline when the user opens Threadbare).
    func runBackgroundArchiveSync() async {
        guard activeSyncProgress == nil else { return }
        await runFlightPackDownload(
            interactive: false,
            downloadOnly: true,
            managedBySystemBackgroundTask: true,
            onSystemProgress: nil
        )
    }

    func runFlightPackDownload(
        interactive: Bool = false,
        storyCountOverride: Int? = nil,
        downloadOnly: Bool = false,
        managedBySystemBackgroundTask: Bool = false,
        runID: UUID? = nil,
        onSystemProgress: (@Sendable (SyncProgress) -> Void)?
    ) async {
        let effectiveRunID = runID ?? UUID()
        if runID == nil {
            activeFlightPackRunID = effectiveRunID
            activeBatchTrackedStoryIDs = []
        } else if activeFlightPackRunID != effectiveRunID {
            return
        }

        var effectiveSettings = downloadSettings
        if let storyCountOverride { effectiveSettings.storiesPerSync = storyCountOverride }
        if interactive {
            effectiveSettings.feedsToSync = [activeFeed]
            effectiveSettings.wifiOnly = false
            effectiveSettings.respectLowDataMode = false
            effectiveSettings.respectLowPowerMode = false
        }

        let usesAI = downloadSettings.enableOnDeviceIntelligenceCleaning && intelligenceAvailability.isAvailable
        let state = FlightPackRunFlags(
            runID: effectiveRunID,
            usesAI: usesAI,
            useCustomActivity: !managedBySystemBackgroundTask
        )
        let syncedCount = (try? await syncCoordinator.syncTopStories(
            settings: effectiveSettings,
            downloadOnly: downloadOnly,
            canContinueProcessing: {
                await MainActor.run { UIApplication.shared.applicationState == .active }
            },
            onProgress: { progress in
                await self.handleFlightPackProgress(progress, flags: state, onSystemProgress: onSystemProgress)
            }
        )) ?? 0

        await finalizeFlightPackRun(syncedCount: syncedCount, interactive: interactive, flags: state)
    }

    /// Finishes offline processing for any previously downloaded `raw_manifest.json` payloads on disk
    /// with live foreground progress (pausing cleanly again if the user backgrounds the app).
    func resumePendingOfflineProcessing() async {
        guard activeSyncProgress == nil,
              activeFlightPackRunID == nil,
              UIApplication.shared.applicationState == .active else { return }
        try? await repository.repairStaleDownloadingStatuses(fileStore: fileStore)
        let stagedIDs = await fileStore.listStagedStoryIDs()
        guard !stagedIDs.isEmpty, activeSyncProgress == nil, activeFlightPackRunID == nil else { return }

        let runID = UUID()
        activeFlightPackRunID = runID
        activeBatchTrackedStoryIDs = Set(stagedIDs)
        let usesAI = downloadSettings.enableOnDeviceIntelligenceCleaning && intelligenceAvailability.isAvailable
        let flags = FlightPackRunFlags(runID: runID, usesAI: usesAI, useCustomActivity: true, awaitingCount: stagedIDs.count)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let processed = await self.syncCoordinator.processAllPendingStagedOffline(
                settings: self.downloadSettings,
                allowOnlineWebArchive: self.isOnline,
                canContinueProcessing: {
                    await MainActor.run { UIApplication.shared.applicationState == .active }
                },
                onProgress: { progress in
                    await self.handleResumeProgress(progress, flags: flags)
                }
            )
            guard self.activeFlightPackRunID == runID, !Task.isCancelled else { return }
            if self.activeFlightPackActivity != nil {
                if flags.pausedAwaitingForeground {
                    await self.finishFlightPackActivityAwaitingForeground(remainingCount: flags.awaitingCount, usesAI: usesAI)
                } else {
                    await self.finishFlightPackActivity(syncedCount: processed, usesAI: usesAI)
                }
            }
            self.activeFlightPackRunID = nil
            self.activeResumeProcessingTask = nil
            self.activeBatchTrackedStoryIDs.removeAll()
            self.activeSyncProgress = nil
            self.finishStageAnimator(paused: flags.pausedAwaitingForeground)
            if processed > 0 || flags.pausedAwaitingForeground {
                self.notifyLibraryChanged()
                self.scheduleWidgetReload()
            }
        }
        activeResumeProcessingTask = task
        await task.value
    }
}

@MainActor
private final class FlightPackRunFlags {
    let runID: UUID
    let usesAI: Bool
    let useCustomActivity: Bool
    var didDownloadAny = false
    var pausedAwaitingForeground = false
    var awaitingCount: Int

    init(runID: UUID, usesAI: Bool, useCustomActivity: Bool, awaitingCount: Int = 0) {
        self.runID = runID
        self.usesAI = usesAI
        self.useCustomActivity = useCustomActivity
        self.awaitingCount = awaitingCount
    }
}

extension AppContainer {
    private func handleFlightPackProgress(
        _ progress: SyncProgress,
        flags: FlightPackRunFlags,
        onSystemProgress: (@Sendable (SyncProgress) -> Void)?
    ) async {
        guard activeFlightPackRunID == flags.runID else { return }
        if let queuedIDs = progress.queuedStoryIDs { activeBatchTrackedStoryIDs.formUnion(queuedIDs) }
        if let storyID = progress.storyID { activeBatchTrackedStoryIDs.insert(storyID) }
        if !progress.isStoryStageTickOnly { onSystemProgress?(progress) }
        if progress.phase == .downloadedAwaitingForeground {
            flags.pausedAwaitingForeground = true
            flags.awaitingCount = max(1, progress.total - (progress.completed < progress.total ? progress.completed : 0))
        }
        if !progress.isStoryStageTickOnly && progress.phase != .complete && progress.total > 0 {
            flags.didDownloadAny = true
            if flags.useCustomActivity && activeFlightPackActivity == nil {
                startFlightPackActivity(totalStories: progress.total, usesAI: flags.usesAI)
            }
        }
        applySyncProgress(progress)
        if flags.useCustomActivity && !progress.isStoryStageTickOnly && activeFlightPackActivity != nil {
            await updateFlightPackActivity(progress: progress)
        }
    }

    private func handleResumeProgress(_ progress: SyncProgress, flags: FlightPackRunFlags) async {
        guard activeFlightPackRunID == flags.runID else { return }
        if progress.phase == .downloadedAwaitingForeground {
            flags.pausedAwaitingForeground = true
            flags.awaitingCount = max(1, progress.total - progress.completed)
        }
        if !progress.isStoryStageTickOnly && progress.phase != .complete && progress.total > 0,
           activeFlightPackActivity == nil {
            startFlightPackActivity(totalStories: progress.total, usesAI: flags.usesAI, initialPhase: .processing)
        }
        applySyncProgress(progress)
        if !progress.isStoryStageTickOnly && activeFlightPackActivity != nil {
            await updateFlightPackActivity(progress: progress)
        }
    }

    private func finalizeFlightPackRun(syncedCount: Int, interactive: Bool, flags: FlightPackRunFlags) async {
        guard activeFlightPackRunID == flags.runID else { return }
        try? await repository.repairStaleDownloadingStatuses(fileStore: fileStore)
        guard activeFlightPackRunID == flags.runID else { return }
        if activeFlightPackActivity != nil {
            if flags.pausedAwaitingForeground {
                await finishFlightPackActivityAwaitingForeground(remainingCount: flags.awaitingCount, usesAI: flags.usesAI)
            } else {
                await finishFlightPackActivity(syncedCount: syncedCount, usesAI: flags.usesAI)
            }
        }
        activeFlightPackRunID = nil
        activeFlightPackTask = nil
        activeBatchTrackedStoryIDs.removeAll()
        activeSyncProgress = nil
        if flags.didDownloadAny {
            finishStageAnimator(paused: flags.pausedAwaitingForeground)
        } else if interactive {
            stageAnimator.finishBulkAlreadyUpToDate()
        }
        notifyLibraryChanged()
        if syncedCount > 0 { scheduleWidgetReload() }
    }

    func finishStageAnimator(paused: Bool) {
        if paused {
            stageAnimator.resetAll()
        } else {
            for storyID in stageAnimator.activeStoryIDs {
                stageAnimator.reportCompleted(for: storyID)
            }
        }
    }
}
