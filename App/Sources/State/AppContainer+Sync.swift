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

    /// Finishes offline processing for any previously downloaded `raw_manifest.json` payloads on disk
    /// with live foreground progress (pausing cleanly again if the user backgrounds the app).
    func resumePendingOfflineProcessing() async {
        guard activeSyncProgress == nil,
              UIApplication.shared.applicationState == .active else { return }
        try? await repository.repairStaleDownloadingStatuses(fileStore: fileStore)
        let stagedIDs = await fileStore.listStagedStoryIDs()
        guard !stagedIDs.isEmpty else { return }

        let usesAI = downloadSettings.enableOnDeviceIntelligenceCleaning && intelligenceAvailability.isAvailable
        var pausedAwaitingForeground = false
        var remainingCount = stagedIDs.count

        let processed = await syncCoordinator.processAllPendingStagedOffline(
            settings: downloadSettings,
            allowOnlineWebArchive: isOnline,
            canContinueProcessing: {
                await MainActor.run { UIApplication.shared.applicationState == .active }
            }
        ) { progress in
            if progress.phase == .downloadedAwaitingForeground {
                await MainActor.run {
                    pausedAwaitingForeground = true
                    remainingCount = max(1, progress.total - progress.completed)
                }
            }
            if !progress.isStoryStageTickOnly && progress.phase != .complete && progress.total > 0 {
                await MainActor.run {
                    if self.activeFlightPackActivity == nil {
                        self.startFlightPackActivity(totalStories: progress.total, usesAI: usesAI, initialPhase: .processing)
                    }
                }
            }
            await MainActor.run { self.applySyncProgress(progress) }
            if !progress.isStoryStageTickOnly,
               await MainActor.run(body: { self.activeFlightPackActivity != nil }) {
                await self.updateFlightPackActivity(progress: progress)
            }
        }

        if activeFlightPackActivity != nil {
            if pausedAwaitingForeground {
                await finishFlightPackActivityAwaitingForeground(remainingCount: remainingCount, usesAI: usesAI)
            } else {
                await finishFlightPackActivity(syncedCount: processed, usesAI: usesAI)
            }
        }
        activeSyncProgress = nil
        if pausedAwaitingForeground {
            stageAnimator.resetAll()
        } else {
            for storyID in stageAnimator.activeStoryIDs {
                stageAnimator.reportCompleted(for: storyID)
            }
        }
        if processed > 0 || pausedAwaitingForeground {
            notifyLibraryChanged()
            scheduleWidgetReload()
        }
    }

    /// Two-way opt-in CloudKit Private DB merge (fetch remote -> merge locally -> push combined).
    /// Respects timestamped local & remote tombstones so removing a bookmark, marking unread,
    /// deleting a highlight, or unmuting a domain never snaps back on sync.
    func syncWithPrivateCloud() async throws {
        guard iCloudSyncEnabled else { return }
        await cloudSync.setEnabled(true)
        let localReset = localReadStateResetAt
        var effectiveResetAt = localReset
        let localTombstones = loadSyncTombstones()
        var mergedTombstones = localTombstones

        if let remote = try await cloudSync.fetchMetadataSnapshot() {
            mergedTombstones = localTombstones.merged(with: remote.tombstones)
            let localResetIsNewer = (localReset ?? .distantPast) > remote.updatedAt
            let remoteResetIsNewer = (remote.readStateResetAt ?? .distantPast) > (lastCloudSyncDate ?? .distantPast)
                && (remote.readStateResetAt ?? .distantPast) > (localReset ?? .distantPast)
            if let remoteReset = remote.readStateResetAt, remoteReset > (effectiveResetAt ?? .distantPast) {
                effectiveResetAt = remoteReset
            }

            // Filter remote additions against local removals so deleted bookmarks/reads/highlights don't resurrect
            let filteredRemoteBookmarks = remote.bookmarkedIDs.filter { localTombstones.unbookmarkedIDs[$0] == nil }
            let filteredRemoteReads = localResetIsNewer
                ? []
                : remote.readStoryIDs.filter { localTombstones.unreadIDs[$0] == nil }
            let filteredRemoteHighlights = remote.highlights.filter { localTombstones.deletedHighlightIDs[$0.id.uuidString] == nil }
            let filteredRemoteExternalLinks = remote.externalLinks.map { link in
                if localTombstones.unbookmarkedIDs[link.storyID] != nil {
                    return SyncedExternalLinkRecord(
                        storyID: link.storyID, url: link.url, title: link.title,
                        isBookmarked: false, isSavedExternal: link.isSavedExternal
                    )
                }
                return link
            }

            try await repository.applyRestoredMetadata(
                bookmarkedStoryIDs: filteredRemoteBookmarks,
                readStoryIDs: filteredRemoteReads,
                highlights: filteredRemoteHighlights,
                externalLinks: filteredRemoteExternalLinks,
                replaceReadState: remoteResetIsNewer
            )

            // Propagate remote removals made since our last sync onto this device
            let syncCutoff = lastCloudSyncDate ?? .distantPast
            let remoteUnbookmarked = remote.tombstones.unbookmarkedIDs.filter { $0.value > syncCutoff }.map(\.key)
            if !remoteUnbookmarked.isEmpty {
                try? await repository.setStoriesBookmarked(ids: remoteUnbookmarked, isBookmarked: false)
            }
            let remoteUnread = remote.tombstones.unreadIDs.filter { $0.value > syncCutoff }.map(\.key)
            if !remoteUnread.isEmpty {
                try? await repository.markStoriesRead(ids: remoteUnread, isRead: false)
            }
            let remoteDeletedHighlights = remote.tombstones.deletedHighlightIDs.filter { $0.value > syncCutoff }.compactMap { UUID(uuidString: $0.key) }
            for hid in remoteDeletedHighlights {
                try? await repository.deleteHighlight(id: hid)
            }

            if remoteResetIsNewer, let remoteReset = remote.readStateResetAt {
                UserDefaults.standard.set(remoteReset.timeIntervalSince1970, forKey: "threadbare.readStateResetAt")
            }

            isApplyingCloudSync = true
            defer { isApplyingCloudSync = false }
            let remoteUnmuted = Set(remote.tombstones.unmutedDomains.filter { $0.value > syncCutoff }.map(\.key))
            if !remoteUnmuted.isEmpty {
                downloadSettings.mutedDomains.removeAll { remoteUnmuted.contains($0.lowercased()) }
            }
            for domain in remote.mutedDomains {
                let lower = domain.lowercased()
                if localTombstones.unmutedDomains[lower] == nil && !downloadSettings.mutedDomains.contains(domain) {
                    downloadSettings.mutedDomains.append(domain)
                }
            }
            if let remoteSettingsData = remote.syncedSettingsJSON,
               let remoteUpdatedAt = remote.settingsUpdatedAt,
               remoteUpdatedAt > localSyncedSettingsUpdatedAt,
               let decoded = try? JSONDecoder().decode(SyncedAppSettings.self, from: remoteSettingsData) {
                applySyncedSettings(decoded, updatedAt: remoteUpdatedAt)
            }
        }

        saveSyncTombstones(mergedTombstones)
        let currentSettingsData = encodeCurrentSyncedSettings()
        let currentSettingsDate = localSyncedSettingsUpdatedAt == .distantPast ? Date.now : localSyncedSettingsUpdatedAt
        let localBundle = try await repository.buildBackupBundle(
            mutedDomains: downloadSettings.mutedDomains,
            syncedSettingsJSON: currentSettingsData,
            settingsUpdatedAt: currentSettingsDate
        )
        try await cloudSync.pushMetadata(
            bookmarkedIDs: localBundle.bookmarkedStoryIDs,
            readStoryIDs: localBundle.readStoryIDs,
            highlights: localBundle.highlights,
            mutedDomains: localBundle.mutedDomains,
            externalLinks: localBundle.externalLinks ?? [],
            tombstones: mergedTombstones,
            syncedSettingsJSON: currentSettingsData,
            settingsUpdatedAt: currentSettingsDate,
            readStateResetAt: effectiveResetAt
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
            highlights: bundle.highlights,
            externalLinks: bundle.externalLinks ?? []
        )
        isApplyingCloudSync = true
        defer { isApplyingCloudSync = false }
        for domain in bundle.mutedDomains where !downloadSettings.mutedDomains.contains(domain) {
            downloadSettings.mutedDomains.append(domain)
        }
        if let settingsData = bundle.syncedSettingsJSON,
           let decoded = try? JSONDecoder().decode(SyncedAppSettings.self, from: settingsData) {
            applySyncedSettings(decoded, updatedAt: bundle.settingsUpdatedAt ?? .now)
        }
        notifyLibraryChanged()
    }

    func encodeCurrentSyncedSettings() -> Data? {
        let payload = SyncedAppSettings(
            typography: typography,
            hideReadStories: downloadSettings.hideReadStories,
            searchLookbackWindow: downloadSettings.searchLookbackWindow,
            openLinksInAppReader: downloadSettings.openLinksInAppReader,
            stripTrackersBeforeArchive: downloadSettings.stripTrackersBeforeArchive,
            feedsToSync: downloadSettings.feedsToSync,
            archiveMode: downloadSettings.archiveMode,
            includeComments: downloadSettings.includeComments,
            maxCommentsPerStory: downloadSettings.maxCommentsPerStory,
            enablePredictivePrefetch: downloadSettings.enablePredictivePrefetch,
            enableOnDeviceIntelligenceCleaning: downloadSettings.enableOnDeviceIntelligenceCleaning,
            enableIntelligenceImageFiltering: downloadSettings.enableIntelligenceImageFiltering,
            playbackSpeedMultiplier: audioReader.playbackSpeedMultiplier,
            selectedVoiceIdentifier: audioReader.selectedVoiceIdentifier
        )
        return try? JSONEncoder().encode(payload)
    }

    private func applySyncedSettings(_ settings: SyncedAppSettings, updatedAt: Date) {
        typography = settings.typography
        downloadSettings.hideReadStories = settings.hideReadStories
        downloadSettings.searchLookbackWindow = settings.searchLookbackWindow
        downloadSettings.openLinksInAppReader = settings.openLinksInAppReader
        downloadSettings.stripTrackersBeforeArchive = settings.stripTrackersBeforeArchive
        if !settings.feedsToSync.isEmpty {
            downloadSettings.feedsToSync = settings.feedsToSync
        }
        downloadSettings.archiveMode = settings.archiveMode
        downloadSettings.includeComments = settings.includeComments
        downloadSettings.maxCommentsPerStory = settings.maxCommentsPerStory
        downloadSettings.enablePredictivePrefetch = settings.enablePredictivePrefetch
        downloadSettings.enableOnDeviceIntelligenceCleaning = settings.enableOnDeviceIntelligenceCleaning
        downloadSettings.enableIntelligenceImageFiltering = settings.enableIntelligenceImageFiltering
        audioReader.playbackSpeedMultiplier = settings.playbackSpeedMultiplier
        if let voiceID = settings.selectedVoiceIdentifier {
            audioReader.selectedVoiceIdentifier = voiceID
        }
        UserDefaults.standard.set(updatedAt.timeIntervalSince1970, forKey: "threadbare.syncedSettingsUpdatedAt")
    }
}

public struct SyncedAppSettings: Codable, Sendable, Equatable {
    public let typography: ReaderTypographySettings
    public let hideReadStories: Bool
    public let searchLookbackWindow: SearchLookbackWindow
    public let openLinksInAppReader: Bool
    public let stripTrackersBeforeArchive: Bool
    public let feedsToSync: Set<FeedType>
    public let archiveMode: ArchiveMode
    public let includeComments: Bool
    public let maxCommentsPerStory: Int
    public let enablePredictivePrefetch: Bool
    public let enableOnDeviceIntelligenceCleaning: Bool
    public let enableIntelligenceImageFiltering: Bool
    public let playbackSpeedMultiplier: Float
    public let selectedVoiceIdentifier: String?
}

extension AppContainer {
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
        // Update Dynamic Island at meaningful milestones (>= 3s apart) plus every phase change to avoid
        // frequent SpringBoard pill re-layout pulses during long batches.
        if !isPhaseChange && !isFinal && Date.now.timeIntervalSince(lastActivityUpdateDate) < 3.0 {
            return
        }
        lastActivityKey = key
        lastActivityPhaseRank = incomingRank
        lastActivityCompleted = isPhaseChange ? progress.completed : max(lastActivityCompleted, progress.completed)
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
        case .downloadedAwaitingForeground:
            activityPhase = .awaitingProcessing
            subtitle = progress.currentTitle
        case .complete:
            activityPhase = .complete
            subtitle = progress.total > 0
                ? "\(progress.total) \(progress.total == 1 ? "post" : "posts") & comments ready offline"
                : "All posts are already saved offline"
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
        if progress.phase == .complete || progress.phase == .downloadedAwaitingForeground {
            activeSyncProgress = nil
            if progress.phase == .complete && progress.total > 0 {
                for storyID in stageAnimator.activeStoryIDs {
                    stageAnimator.reportCompleted(for: storyID)
                }
            } else if progress.phase == .downloadedAwaitingForeground {
                stageAnimator.resetAll()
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

        guard !progress.isStoryStageTickOnly else { return }

        let currentRank = activeSyncProgress.map { Self.phaseRank(for: $0.phase) } ?? -1
        let incomingRank = Self.phaseRank(for: progress.phase)
        if incomingRank < currentRank { return }
        let isNewPhase = incomingRank > currentRank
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
