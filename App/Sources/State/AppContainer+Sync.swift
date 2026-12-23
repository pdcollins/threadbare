import ArticleArchiver
import Foundation
import HNCore
import OfflineStorage

public extension AppContainer {
    /// Predictively queues the next uncached unread story (e.g. #11 when reading #1 of Top 10)
    /// whenever the user is actively reading and no other downloads are running.
    func schedulePredictivePrefetch(afterReading story: Story) {
        guard downloadSettings.enablePredictivePrefetch,
              activeSyncProgress == nil,
              storySyncStages.isEmpty else { return }

        predictivePrefetchTask?.cancel()
        let feed = activeFeed
        predictivePrefetchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1_200))
            guard !Task.isCancelled, let self else { return }
            guard self.activeSyncProgress == nil, self.storySyncStages.isEmpty else { return }

            let settings = self.downloadSettings
            guard let nextStory = await self.syncCoordinator.nextPredictiveStoryToPrefetch(
                in: feed,
                settings: settings
            ) else { return }
            guard !Task.isCancelled, self.activeSyncProgress == nil, self.storySyncStages[nextStory.id] == nil else {
                return
            }

            self.stageAnimator.reportStage(.downloading(progress: 0.25), for: nextStory.id)
            defer {
                self.stageAnimator.reportCompleted(for: nextStory.id)
                self.notifyLibraryChanged()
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
