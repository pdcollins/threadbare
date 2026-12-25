import ArticleArchiver
import HNCore
import OfflineStorage
import SwiftUI

extension ArticleReaderView {
    func loadOrDownloadOnTheFly() async {
        let targetStoryID = story.id
        activeStoryBox.currentID = targetStoryID
        currentStatus = story.offlineStatus
        downloadFailedOffline = false
        let restoredProgress = container.repository.fetchReadingProgressSync(for: targetStoryID)
        initialScrollProgress = restoredProgress
        progressBox.progress = restoredProgress
        savedPDFPage = container.repository.fetchPDFPageSync(for: targetStoryID)
        embeddedLinks = EmbeddedLinkExtractor.extractArticleLinks(from: story.textHTML, excluding: story.url)

        let syncArchive = try? await container.repository.fetchArchive(storyID: targetStoryID)
        guard !Task.isCancelled, activeStoryBox.currentID == targetStoryID else { return }
        let dir = container.fileStore.storyDirectoryURL(for: targetStoryID)
        let validArchive = Self.archiveHasLocalFile(syncArchive, in: dir, allowPlainTextFallback: !container.isOnline) ? syncArchive : nil
        archive = validArchive
        storyDirectory = dir
        let alreadyMountedLiveWeb = ReaderWebViewPool.shared.hasEntry(for: ReaderWebViewPoolKey(storyID: targetStoryID, slot: .liveWeb))
        if validArchive == nil && Self.canShowLiveWebPreview(for: story, isOnline: container.isOnline, in: dir) {
            liveWebStoryID = targetStoryID
            lockedLiveWebStoryID = (alreadyMountedLiveWeb || Self.existingStagedRawHTMLURL(in: dir) == nil) ? targetStoryID : nil
            hasWebArchive = true
            viewMode = .webArchive
        } else if alreadyMountedLiveWeb && viewMode == .webArchive && validArchive?.pdfPath == nil {
            liveWebStoryID = targetStoryID
            lockedLiveWebStoryID = targetStoryID
            hasWebArchive = true
        } else {
            liveWebStoryID = nil
            lockedLiveWebStoryID = nil
            selectDefaultViewMode(for: validArchive)
        }
        await syncLoadedStoryStatus(validArchive: validArchive, targetStoryID: targetStoryID)

        await refreshEmbeddedArchives()
        guard !Task.isCancelled, activeStoryBox.currentID == targetStoryID else { return }
        let existingRow = try? await container.repository.fetchStory(id: targetStoryID)
        let wasAlreadyRead = existingRow?.isRead ?? story.isRead
        if existingRow == nil {
            try? await container.repository.ensureStoryExists(story)
        }
        try? await container.repository.markRead(storyID: targetStoryID)
        if !wasAlreadyRead {
            container.recordReadChange(storyIDs: [targetStoryID], isRead: true)
            container.notifyLibraryChanged()
            container.scheduleAutoCloudSync()
        }
        container.schedulePredictivePrefetch(afterReading: story)
        await resolveMissingArchive(targetStoryID: targetStoryID)
        guard !Task.isCancelled, activeStoryBox.currentID == targetStoryID else { return }
        checkedStoryID = targetStoryID
    }

    func syncLoadedStoryStatus(validArchive: ArchivedArticle?, targetStoryID: Int) async {
        if let validArchive {
            checkedStoryID = targetStoryID
            let expectedStatus: OfflineStatus
            if validArchive.pdfPath != nil {
                expectedStatus = .pdfCached
            } else if validArchive.readerHTMLPath == nil && validArchive.webArchivePath != nil {
                expectedStatus = .webArchiveOnly
            } else if validArchive.webArchivePath != nil {
                expectedStatus = .webArchiveCached
            } else {
                expectedStatus = .readerCached
            }
            let persistedStatus = (try? await container.repository.fetchStory(id: targetStoryID))?.offlineStatus ?? story.offlineStatus
            currentStatus = expectedStatus
            let isActivelyRedownloading = persistedStatus == .downloading && container.inFlightStoryTasks[targetStoryID] != nil
            if persistedStatus != expectedStatus && !isActivelyRedownloading {
                try? await container.repository.updateOfflineStatus(storyID: targetStoryID, status: expectedStatus)
                container.notifyLibraryChanged()
            }
        } else if story.url == nil {
            checkedStoryID = targetStoryID
            let persistedStatus = (try? await container.repository.fetchStory(id: targetStoryID))?.offlineStatus ?? story.offlineStatus
            if !persistedStatus.isAvailableOffline {
                try? await container.repository.updateOfflineStatus(storyID: targetStoryID, status: .readerCached)
                container.notifyLibraryChanged()
            }
        } else {
            visibleRenderKey = nil
        }
    }

    func resolveMissingArchive(targetStoryID: Int) async {
        guard await awaitInFlightArchiveIfNeeded(targetStoryID: targetStoryID) else { return }
        let stagedResult = await processStagedPayloadIfNeeded(targetStoryID: targetStoryID)
        guard stagedResult.shouldContinue else { return }
        let didAttemptStagedProcessing = stagedResult.didAttempt

        if archive == nil, let freshlyCached = try? await container.repository.fetchArchive(storyID: targetStoryID) {
            guard !Task.isCancelled, activeStoryBox.currentID == targetStoryID else { return }
            if Self.archiveHasLocalFile(freshlyCached, in: container.fileStore.storyDirectoryURL(for: targetStoryID), allowPlainTextFallback: !container.isOnline) {
                archive = freshlyCached; selectDefaultViewMode(for: freshlyCached)
            }
        }
        if archive == nil, story.url != nil {
            // Avoid immediately re-downloading if we just processed a staged payload or the site is known paywalled.
            let alreadyResolvedUnavailable = didAttemptStagedProcessing
                && (currentStatus == .failed || currentStatus == .commentsOnlyPaywalled)
            if !alreadyResolvedUnavailable {
                await downloadOnDemand()
            }
        } else if !embeddedLinks.isEmpty {
            await prefetchMissingEmbeddedLinks()
        }
    }

    private func awaitInFlightArchiveIfNeeded(targetStoryID: Int) async -> Bool {
        guard archive == nil, let inFlight = container.inFlightStoryTasks[targetStoryID] else { return true }
        await inFlight.value
        guard !Task.isCancelled, activeStoryBox.currentID == targetStoryID else { return false }
        let fetched = try? await container.repository.fetchArchive(storyID: targetStoryID)
        let dir = container.fileStore.storyDirectoryURL(for: targetStoryID)
        if let fetched, Self.archiveHasLocalFile(fetched, in: dir, allowPlainTextFallback: !container.isOnline) {
            archive = fetched
            selectDefaultViewMode(for: fetched)
            await syncLoadedStoryStatus(validArchive: fetched, targetStoryID: targetStoryID)
        }
        return true
    }

    private func processStagedPayloadIfNeeded(targetStoryID: Int) async -> (didAttempt: Bool, shouldContinue: Bool) {
        guard archive == nil, container.archiver.hasStagedRawPayload(storyID: targetStoryID) else {
            return (false, true)
        }
        isProcessingStaged = true
        defer { isProcessingStaged = false }
        var interactiveSettings = container.downloadSettings
        interactiveSettings.wifiOnly = false
        interactiveSettings.respectLowDataMode = false
        if let offlineStatus = await container.syncCoordinator.processStagedStoryIfPresent(story, settings: interactiveSettings) {
            guard !Task.isCancelled, activeStoryBox.currentID == targetStoryID else { return (true, false) }
            currentStatus = offlineStatus
            let fetched = try? await container.repository.fetchArchive(storyID: targetStoryID)
            let dir = container.fileStore.storyDirectoryURL(for: targetStoryID)
            archive = Self.archiveHasLocalFile(fetched, in: dir, allowPlainTextFallback: !container.isOnline) ? fetched : nil
            selectDefaultViewMode(for: archive)
            container.notifyLibraryChanged()
        }
        return (true, true)
    }

    func reloadCachedArchiveIfAvailable() {
        let dir = container.fileStore.storyDirectoryURL(for: story.id)
        guard let freshlyCached = container.repository.fetchArchiveSync(storyID: story.id),
              Self.archiveHasLocalFile(freshlyCached, in: dir, allowPlainTextFallback: !container.isOnline) else { return }
        let archiveChanged = archive?.storyID != story.id
            || archive?.archivedAt != freshlyCached.archivedAt
            || archive?.webArchivePath != freshlyCached.webArchivePath
            || archive?.readerHTMLPath != freshlyCached.readerHTMLPath
        guard archiveChanged else { return }
        let wasAlreadyDisplayingArchive = archive?.storyID == story.id
        archive = freshlyCached; storyDirectory = dir; checkedStoryID = story.id
        if wasAlreadyDisplayingArchive {
            hasWebArchive = Self.existingWebArchiveURL(for: freshlyCached, in: dir) != nil
                || (liveWebStoryID == story.id && Self.canShowLiveWebPreview(for: story, isOnline: container.isOnline, in: dir))
        } else {
            selectDefaultViewMode(for: freshlyCached)
        }
        let targetID = story.id
        Task { await syncLoadedStoryStatus(validArchive: freshlyCached, targetStoryID: targetID) }
    }

    func refreshEmbeddedArchives() async {
        var found: [URL: ArchivedArticle] = [:]
        for link in embeddedLinks {
            if let cached = try? await container.repository.fetchArchive(storyID: URLSanitizer.stableSyntheticID(for: link)) { found[link] = cached }
        }
        embeddedArchives = found
    }

    func prefetchMissingEmbeddedLinks() async {
        guard embeddedArchives.count < embeddedLinks.count else { return }
        var settings = container.downloadSettings
        settings.wifiOnly = false; settings.respectLowDataMode = false; settings.includeComments = true
        await container.syncCoordinator.archiveEmbeddedLinks(in: story, settings: settings); await refreshEmbeddedArchives()
    }

    func triggerTrackedDownloadOnDemand() {
        onDemandDownloadTask?.cancel()
        onDemandDownloadTask = Task { await downloadOnDemand(isManualRetry: true) }
    }

    func downloadOnDemand(isManualRetry: Bool = false) async {
        let targetStoryID = story.id
        guard !isDownloading else { return }
        if let articleURL = story.url, SocialPostArchiver.parseTarget(from: articleURL) == nil,
           SocialPostArchiver.unsupportedPlatformName(for: articleURL) != nil {
            currentStatus = .commentsOnlyPaywalled; checkedStoryID = targetStoryID
            try? await container.repository.ensureStoryExists(story)
            try? await container.repository.updateOfflineStatus(storyID: targetStoryID, status: .commentsOnlyPaywalled)
            container.notifyLibraryChanged(); return
        }
        isDownloading = true; downloadFailedOffline = false
        defer { if activeStoryBox.currentID == targetStoryID { isDownloading = false } }

        // If an active batch download already owns this story, don't overwrite its status to `.failed`.
        if container.inFlightStoryTasks[targetStoryID] == nil,
           container.activeFlightPackRunID != nil,
           container.activeBatchTrackedStoryIDs.contains(targetStoryID) {
            return
        }

        if isManualRetry {
            ReaderWebViewPool.shared.invalidate(for: targetStoryID)
            lockedLiveWebStoryID = nil
        }
        container.ensureStoryDownloadStarted(story, force: true)
        if let inFlight = container.inFlightStoryTasks[targetStoryID] { await inFlight.value }
        guard !Task.isCancelled, activeStoryBox.currentID == targetStoryID else { return }
        let refreshedStory = try? await container.repository.fetchStory(id: targetStoryID)
        let fetchedArchive = try? await container.repository.fetchArchive(storyID: targetStoryID)
        let dir = (try? await container.fileStore.storyDirectory(for: targetStoryID)) ?? container.fileStore.storyDirectoryURL(for: targetStoryID)
        guard !Task.isCancelled, activeStoryBox.currentID == targetStoryID else { return }
        currentStatus = refreshedStory?.offlineStatus ?? story.offlineStatus
        archive = Self.archiveHasLocalFile(fetchedArchive, in: dir) ? fetchedArchive : nil
        storyDirectory = dir
        selectDefaultViewMode(for: archive)
        if let validArchive = archive {
            await syncLoadedStoryStatus(validArchive: validArchive, targetStoryID: targetStoryID)
        } else {
            await handleFailedOnDemandDownload(targetStoryID: targetStoryID)
        }
    }

    private func handleFailedOnDemandDownload(targetStoryID: Int) async {
        if !container.isOnline { downloadFailedOffline = true }
        let isStillInProgress = currentStatus == .downloading || currentStatus == .stagedPendingProcessing
        guard !isStillInProgress, currentStatus != .failed, currentStatus != .commentsOnlyPaywalled else { return }
        try? await container.repository.ensureStoryExists(story)
        let resolved = (try? await container.repository.updateOfflineStatusIfUnarchived(storyID: targetStoryID, status: .failed)) ?? .failed
        currentStatus = resolved
        container.notifyLibraryChanged()
    }

    func handleReaderLinkTap(_ url: URL) {
        let scheme = url.scheme?.lowercased()
        let isHTTP = scheme == "http" || scheme == "https"
        if let hnItemID = URLSanitizer.extractHackerNewsItemID(from: url) {
            container.navigateToStory(id: hnItemID, openComments: false)
        } else if isHTTP, container.downloadSettings.openLinksInAppReader {
            tappedLinkURL = url
        } else {
            openURL(url)
        }
    }

    func handleScrollProgress(_ progress: Double) {
        let clamped = min(1.0, max(0.0, progress))
        if abs(progressBox.progress - clamped) > 0.001 || clamped == 0 || clamped == 1 {
            progressBox.progress = clamped
        }
        let targetStoryID = story.id
        scrollSaveTask?.cancel()
        scrollSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            try? await container.repository.saveReadingProgress(clamped, for: targetStoryID)
        }
    }

    func persistPDFPage(_ page: Int) {
        savedPDFPage = page
        let targetStoryID = story.id
        Task { try? await container.repository.savePDFPage(page, for: targetStoryID) }
    }

    func selectDefaultViewMode(for resolved: ArchivedArticle?) {
        let dir = activeDirectory
        let hasValidWeb = Self.existingWebArchiveURL(for: resolved, in: dir) != nil
        if (liveWebStoryID == story.id || lockedLiveWebStoryID == story.id) && viewMode == .webArchive && resolved?.pdfPath == nil {
            hasWebArchive = hasValidWeb || Self.canShowLiveWebPreview(for: story, isOnline: container.isOnline, in: dir)
            return
        }
        if viewMode == .webArchive && hasValidWeb && resolved?.pdfPath == nil {
            hasWebArchive = true
            return
        }
        hasWebArchive = hasValidWeb || (resolved == nil && Self.canShowLiveWebPreview(for: story, isOnline: container.isOnline, in: dir))
        if resolved?.pdfPath != nil { viewMode = .pdf } else if resolved?.readerHTMLPath != nil { viewMode = .reader } else { viewMode = hasValidWeb ? .webArchive : .reader }
    }
}
