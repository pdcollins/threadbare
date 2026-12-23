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
        let statusText = storySyncStages[story.id] != nil ? "Processing article..." : "Downloading article..."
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
            return fetched?.plainText ?? story.textHTML ?? story.title
        }
    }

    /// Enqueues an article for listening, downloading and processing it first if not yet cached.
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
        Task { [weak self] in
            guard let self else { return }
            if story.url != nil {
                await self.archiveStoryImmediately(story)
            }
            let fetched = try? await self.repository.fetchArchive(storyID: story.id)
            let text = fetched?.plainText ?? story.textHTML ?? story.title
            self.audioReader.enqueue(
                storyID: story.id,
                storyTitle: story.title,
                plainText: text,
                sourceDomain: story.domain,
                artworkDirectory: dir
            )
        }
    }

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
