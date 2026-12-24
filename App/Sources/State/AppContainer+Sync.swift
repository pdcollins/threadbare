@preconcurrency import ActivityKit
import ArticleArchiver
import AudioReader
import Foundation
import HNCore
import OfflineStorage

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
            audioReader.showPlaybackNotice("Download this article while online to listen offline.")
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
            audioReader.showPlaybackNotice("Download this article while online to queue offline audio.")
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
            var interactiveSettings = await MainActor.run { self.downloadSettings }
            interactiveSettings.wifiOnly = false
            interactiveSettings.respectLowDataMode = false
            interactiveSettings.includeComments = true
            _ = try? await syncCoordinator.archiveSingleStory(story, settings: interactiveSettings) { stage in
                await MainActor.run {
                    self.stageAnimator.reportStage(stage, for: story.id)
                    let label = (stage == .downloadedPendingProcessing || { if case .processing = stage { return true }; return false }())
                        ? "Processing..."
                        : "Downloading..."
                    self.audioReader.updateQueuedItemStatus(id: placeholderID, status: label)
                }
            }
            await MainActor.run {
                self.stageAnimator.reportCompleted(for: story.id)
                self.scheduleLibraryRefresh()
            }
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
            let stillIdle = await MainActor.run {
                self.activeSyncProgress == nil && self.stageAnimator.currentStage(for: nextStory.id) == nil
            }
            guard !Task.isCancelled, stillIdle else { return }

            await MainActor.run {
                self.stageAnimator.reportStage(.downloading(progress: 0.25), for: nextStory.id)
            }
            defer {
                Task { @MainActor in
                    self.stageAnimator.reportCompleted(for: nextStory.id)
                    self.scheduleLibraryRefresh()
                }
            }
            _ = try? await self.syncCoordinator.archiveSingleStory(nextStory, settings: settings) { stage in
                await MainActor.run {
                    self.stageAnimator.reportStage(stage, for: nextStory.id)
                }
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

    /// Runs scheduled background archive sync while publishing live per-story stages to the UI if foregrounded.
    func runBackgroundArchiveSync() async {
        guard activeSyncProgress == nil else { return }
        await runFlightPackDownload(interactive: false, onSystemProgress: nil)
    }

    /// Finishes offline processing for any previously downloaded `raw_manifest.json` payloads on disk.
    func resumePendingOfflineProcessing() async {
        guard activeSyncProgress == nil else { return }
        try? await repository.resetStaleDownloadingStatuses()
        let processed = await syncCoordinator.processAllPendingStagedOffline(settings: downloadSettings)
        if processed > 0 {
            notifyLibraryChanged()
        }
    }

    /// Two-way opt-in CloudKit Private DB merge (fetch remote -> merge locally -> push combined).
    func syncWithPrivateCloud() async throws {
        guard iCloudSyncEnabled else { return }
        await cloudSync.setEnabled(true)
        if let remote = try await cloudSync.fetchMetadataSnapshot() {
            try await repository.applyRestoredMetadata(
                bookmarkedStoryIDs: remote.bookmarkedIDs,
                readStoryIDs: remote.readStoryIDs,
                highlights: remote.highlights
            )
            for domain in remote.mutedDomains where !downloadSettings.mutedDomains.contains(domain) {
                downloadSettings.mutedDomains.append(domain)
            }
        }
        let localBundle = try await repository.buildBackupBundle(mutedDomains: downloadSettings.mutedDomains)
        try await cloudSync.pushMetadata(
            bookmarkedIDs: localBundle.bookmarkedStoryIDs,
            readStoryIDs: localBundle.readStoryIDs,
            highlights: localBundle.highlights,
            mutedDomains: localBundle.mutedDomains
        )
        lastCloudSyncDate = .now
        notifyLibraryChanged()
    }

    func restoreJSONBackup(from url: URL) async throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let bundle = try await cloudSync.importJSONBackup(from: data)
        try await repository.applyRestoredMetadata(
            bookmarkedStoryIDs: bundle.bookmarkedStoryIDs,
            readStoryIDs: bundle.readStoryIDs,
            highlights: bundle.highlights
        )
        for domain in bundle.mutedDomains where !downloadSettings.mutedDomains.contains(domain) {
            downloadSettings.mutedDomains.append(domain)
        }
        notifyLibraryChanged()
    }
}

extension AppContainer {
    func startFlightPackActivity(totalStories: Int, usesAI: Bool) {
        let initialState = FlightPackActivityAttributes.ContentState(
            phase: .downloading, completedStories: 0, totalStories: totalStories,
            currentTitle: "Downloading \(totalStories) articles...", usesIntelligence: usesAI
        )
        lastActivityKey = ""
        lastActivityUpdateDate = .now
        activeFlightPackActivity = try? Activity.request(
            attributes: FlightPackActivityAttributes(),
            content: .init(state: initialState, staleDate: nil)
        )
    }

    func finishFlightPackActivity(syncedCount: Int, usesAI: Bool) async {
        let finalSummary = syncedCount > 0
            ? "\(syncedCount) \(syncedCount == 1 ? "article" : "articles") & comments ready offline"
            : "All articles are already saved offline"
        let finalState = FlightPackActivityAttributes.ContentState(
            phase: .complete, completedStories: max(1, syncedCount), totalStories: max(1, syncedCount),
            currentTitle: finalSummary, usesIntelligence: usesAI
        )
        await activeFlightPackActivity?.end(
            .init(state: finalState, staleDate: nil),
            dismissalPolicy: .after(.now.addingTimeInterval(15))
        )
        activeFlightPackActivity = nil
    }

    func updateFlightPackActivity(progress: SyncProgress) async {
        let key = "\(progress.phase.rawValue):\(progress.completed):\(progress.total)"
        guard key != lastActivityKey else { return }
        let phasePrefix = "\(progress.phase.rawValue):"
        let isPhaseChange = !lastActivityKey.hasPrefix(phasePrefix)
        let isFinal = progress.phase == .complete || progress.completed >= progress.total
        // Update Dynamic Island at meaningful milestones (>= 3s apart) plus every phase change to avoid
        // frequent SpringBoard pill re-layout pulses during long batches.
        if !isPhaseChange && !isFinal && Date.now.timeIntervalSince(lastActivityUpdateDate) < 3.0 {
            return
        }
        lastActivityKey = key
        lastActivityUpdateDate = .now

        let activityPhase: FlightPackActivityPhase
        let subtitle: String
        switch progress.phase {
        case .downloading:
            activityPhase = .downloading
            subtitle = progress.currentTitle
        case .processing:
            activityPhase = .processing
            subtitle = progress.currentTitle
        case .complete:
            activityPhase = .complete
            subtitle = progress.total > 0
                ? "\(progress.total) \(progress.total == 1 ? "article" : "articles") & comments ready offline"
                : "All articles are already saved offline"
        }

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

    func applySyncProgress(_ progress: SyncProgress) {
        if progress.phase == .complete {
            activeSyncProgress = nil
            if progress.total > 0 {
                for storyID in stageAnimator.activeStoryIDs {
                    stageAnimator.reportCompleted(for: storyID)
                }
            }
            scheduleLibraryRefresh()
            return
        }

        if let queuedIDs = progress.queuedStoryIDs {
            stageAnimator.transitionBulkCheckingToActiveDownload()
            stageAnimator.reportStage(.downloading(progress: 0.12), for: StoryStageAnimator.bulkTrackID)
            for storyID in queuedIDs where stageAnimator.currentStage(for: storyID) == nil {
                stageAnimator.reportStage(.downloading(progress: 0.18), for: storyID)
            }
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

        let isNewPhase = activeSyncProgress?.phase != progress.phase
        let isAdvancing = progress.completed >= (activeSyncProgress?.completed ?? 0)
        if isNewPhase || isAdvancing {
            activeSyncProgress = progress
            let fraction = Double(progress.completed) / Double(max(1, progress.total))
            if progress.phase == .processing {
                stageAnimator.reportStage(.processing(progress: max(0.12, fraction)), for: StoryStageAnimator.bulkTrackID)
            } else {
                stageAnimator.reportStage(.downloading(progress: max(0.12, fraction)), for: StoryStageAnimator.bulkTrackID)
            }
        }
    }
}
