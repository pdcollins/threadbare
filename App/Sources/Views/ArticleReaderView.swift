import ArticleArchiver
import HNCore
import OfflineStorage
import SwiftUI
import UIKit

enum ReaderDisplayMode: String, CaseIterable, Identifiable {
    case reader = "Reader"
    case webArchive = "Web"
    case pdf = "PDF"
    var id: String { rawValue }
}

struct ArticleReaderView: View {
    let story: Story
    @Binding var viewMode: ReaderDisplayMode
    @Binding var hasWebArchive: Bool
    @Binding var archive: ArchivedArticle?
    @Binding var storyDirectory: URL?
    var onOpenComments: (() -> Void)?

    @Environment(AppContainer.self) private var container
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var currentStatus: OfflineStatus = .notDownloaded
    @State private var isDownloading = false
    @State private var downloadFailedOffline = false
    @State private var checkedStoryID: Int?
    @State private var visibleRenderKey: String?
    @State private var showSettingsSheet = false
    @State private var tappedLinkURL: URL?
    @State private var expandedImage: ExpandedImageItem?
    @State private var embeddedLinks: [URL] = []
    @State private var embeddedArchives: [URL: ArchivedArticle] = [:]
    @State private var liveWebStoryID: Int?
    @State private var dismissedReadyPillStoryID: Int?

    init(
        story: Story, viewMode: Binding<ReaderDisplayMode>, hasWebArchive: Binding<Bool>,
        archive: Binding<ArchivedArticle?>, storyDirectory: Binding<URL?>, onOpenComments: (() -> Void)? = nil
    ) {
        self.story = story; self._viewMode = viewMode; self._hasWebArchive = hasWebArchive
        self._archive = archive; self._storyDirectory = storyDirectory; self.onOpenComments = onOpenComments
        let initialKey = "\(story.id)-\(viewMode.wrappedValue.rawValue)"
        let isSameUnfold = ReaderWebViewPool.shared.activeVisibleRenderKey == initialKey
        self._visibleRenderKey = State(initialValue: isSameUnfold ? initialKey : nil)
    }

    private var activeArchive: ArchivedArticle? {
        let dir = activeDirectory; let allowText = !container.isOnline
        if let archive, archive.storyID == story.id, Self.archiveHasLocalFile(archive, in: dir, allowPlainTextFallback: allowText) { return archive }
        let fetched = container.repository.fetchArchiveSync(storyID: story.id)
        return Self.archiveHasLocalFile(fetched, in: dir, allowPlainTextFallback: allowText) ? fetched : nil
    }

    private var activeDirectory: URL {
        if let storyDirectory, archive?.storyID == story.id, storyDirectory.lastPathComponent == String(story.id) {
            return storyDirectory
        }
        return container.fileStore.storyDirectoryURL(for: story.id)
    }

    private var themeBackgroundUIColor: UIColor { container.typography.theme.swiftUIBackgroundColor.map { UIColor($0) } ?? .systemBackground }
    private var stageBox: StoryStageBox { container.stageAnimator.box(for: story.id) }
    private var currentRenderKey: String { "\(story.id)-\(viewMode.rawValue)" }
    private var isAwaitingFadeIn: Bool { visibleRenderKey != currentRenderKey && viewMode != .pdf }
    private var isShowingLiveWeb: Bool {
        viewMode == .webArchive && story.url != nil && activeArchive?.pdfPath == nil
            && (liveWebStoryID == story.id || (activeArchive == nil && Self.canShowLiveWebPreview(for: story, isOnline: container.isOnline)))
    }
    private var fadeInWatchdogKey: String { "\(currentRenderKey)-\(activeArchive?.archivedAt.timeIntervalSince1970 ?? 0)-\(isShowingLiveWeb)" }
    private var isOversizedPDF: Bool { story.url?.pathExtension.lowercased() == "pdf" && currentStatus == .commentsOnlyPaywalled && activeArchive == nil }

    var body: some View {
        VStack(spacing: 0) {
            if currentStatus == .commentsOnlyPaywalled && story.url != nil && activeArchive == nil && !isOversizedPDF {
                ArticlePaywallBanner(articleURL: story.url) { openURL($0) }
            }
            if !embeddedLinks.isEmpty {
                EmbeddedLinksStripView(
                    links: embeddedLinks,
                    cachedArchives: embeddedArchives,
                    onSelect: { tappedLinkURL = $0 }
                )
                Divider()
            }
            readerBody
        }
        .background(container.typography.theme.swiftUIBackgroundColor ?? Color(.systemBackground))
        .sheet(item: $tappedLinkURL) { LinkedArticleReaderSheet(url: $0) }
        .sheet(isPresented: $showSettingsSheet) { SettingsView() }
        .fullScreenCover(item: $expandedImage) { ImageLightboxView(item: $0) }
        .task(id: story.id) { await loadOrDownloadOnTheFly() }
        .task(id: fadeInWatchdogKey) {
            guard activeArchive != nil || story.url == nil || isShowingLiveWeb else { return }
            let targetKey = currentRenderKey
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, visibleRenderKey != targetKey, currentRenderKey == targetKey else { return }
            visibleRenderKey = targetKey; ReaderWebViewPool.shared.activeVisibleRenderKey = targetKey
        }
        .onChange(of: story.id) { _, _ in
            if visibleRenderKey != currentRenderKey { visibleRenderKey = nil }
            if liveWebStoryID != story.id { liveWebStoryID = nil }
        }
        .onChange(of: viewMode) { _, newMode in
            if visibleRenderKey != currentRenderKey { visibleRenderKey = nil }
            if newMode == .reader && activeArchive != nil { liveWebStoryID = nil }
        }
        .onChange(of: container.libraryRevision) { _, _ in reloadCachedArchiveIfAvailable() }
        .onChange(of: stageBox.stage) { _, newStage in if newStage == nil { reloadCachedArchiveIfAvailable() } }
    }

    @ViewBuilder
    private var readerBody: some View {
        let resolvedArchive = activeArchive
        let showLiveWeb = isShowingLiveWeb
        let isStillLoading = !showLiveWeb && resolvedArchive == nil
            && (isDownloading || stageBox.stage != nil || (checkedStoryID != story.id && story.url != nil))

        ZStack(alignment: .bottom) {
            if showLiveWeb, let articleURL = story.url {
                OfflineHTMLWebView(
                    content: .liveURL(url: articleURL), poolKey: ReaderWebViewPoolKey(storyID: story.id, slot: .liveWeb),
                    backgroundColor: themeBackgroundUIColor, onLinkTapped: { handleReaderLinkTap($0) }, onFirstPaint: { markPainted(for: currentRenderKey) }
                ).opacity(isAwaitingFadeIn ? 0 : 1)
                if dismissedReadyPillStoryID != story.id, resolvedArchive != nil || isDownloading || stageBox.stage != nil {
                    LiveWebPreviewPill(
                        isReaderReady: resolvedArchive != nil, statusText: loadingStatusText,
                        onSwitchToReader: { liveWebStoryID = nil; viewMode = .reader }, onDismiss: { dismissedReadyPillStoryID = story.id }
                    ).padding(.bottom, 16).transition(.move(edge: .bottom).combined(with: .opacity))
                }
            } else if let resolvedArchive {
                renderedArchiveView(resolvedArchive)
                    .opacity(isAwaitingFadeIn ? 0 : 1)
            } else if let selfText = story.textHTML, !selfText.isEmpty {
                renderedSelfTextView(selfText)
                    .opacity(isAwaitingFadeIn ? 0 : 1)
            } else if story.url == nil {
                ArticleDiscussionOnlyPostView(story: story, onOpenComments: onOpenComments)
                    .transition(.opacity)
            } else if !isStillLoading && checkedStoryID == story.id {
                if let articleURL = story.url,
                   let platform = SocialPostArchiver.unsupportedPlatformName(for: articleURL) {
                    ArticleUnsupportedSourceView(story: story, platformName: platform, onOpenInBrowser: { openURL($0) }, onOpenComments: onOpenComments)
                        .transition(.opacity)
                } else {
                    ArticleOfflineFallbackView(
                        story: story, isOfflineError: downloadFailedOffline,
                        pdfSizeLimitMB: isOversizedPDF ? container.downloadSettings.maxPDFSizeMB : nil,
                        onRetry: { Task { await downloadOnDemand() } },
                        onOpenSettings: { showSettingsSheet = true }, onOpenInBrowser: { openURL($0) }
                    )
                    .transition(.opacity)
                }
            }

            if isStillLoading {
                ArticleEditorialLoadingView(story: story, statusText: loadingStatusText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(container.typography.theme.swiftUIBackgroundColor ?? Color(.systemBackground))
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.26), value: isStillLoading)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.24), value: visibleRenderKey)
    }

    private var loadingStatusText: String {
        switch stageBox.stage {
        case .downloadedPendingProcessing, .processing: "Processing..."
        case .downloading, nil: "Downloading..."
        }
    }

    @ViewBuilder
    private func renderedArchiveView(_ resolvedArchive: ArchivedArticle) -> some View {
        let dir = activeDirectory
        switch viewMode {
        case .pdf:
            if let pdfPath = resolvedArchive.pdfPath {
                PDFKitView(fileURL: dir.appendingPathComponent(pdfPath), initialPage: story.url.flatMap(URLSanitizer.extractPDFPageNumber))
            } else { renderedReaderArchive(resolvedArchive, dir: dir) }
        case .webArchive:
            if let waURL = Self.existingWebArchiveURL(for: resolvedArchive, in: dir) {
                OfflineHTMLWebView(
                    content: .webArchive(fileURL: waURL, originalURL: resolvedArchive.sourceURL, revision: resolvedArchive.archivedAt.timeIntervalSince1970),
                    poolKey: ReaderWebViewPoolKey(storyID: story.id, slot: .webArchive), backgroundColor: themeBackgroundUIColor,
                    onLinkTapped: { handleReaderLinkTap($0) }, onFirstPaint: { markPainted(for: currentRenderKey) }
                )
            } else { renderedReaderArchive(resolvedArchive, dir: dir) }
        case .reader:
            renderedReaderArchive(resolvedArchive, dir: dir)
        }
    }
}

private extension ArticleReaderView {
    @ViewBuilder
    func renderedReaderArchive(_ resolvedArchive: ArchivedArticle, dir: URL) -> some View {
        let diskHTML = resolvedArchive.readerHTMLPath.flatMap { try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }
        if let rawHTML = diskHTML, Self.hasVisibleReaderContent(rawHTML) {
            styledReaderWebView(archive: resolvedArchive, bodyHTML: rawHTML, dir: dir)
        } else if !resolvedArchive.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let escaped = resolvedArchive.plainText
                .replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            let fallbackHTML = escaped.components(separatedBy: "\n\n").map { "<p>\($0)</p>" }.joined()
            styledReaderWebView(archive: resolvedArchive, bodyHTML: fallbackHTML, dir: dir)
        } else if let waURL = Self.existingWebArchiveURL(for: resolvedArchive, in: dir) {
            OfflineHTMLWebView(
                content: .webArchive(fileURL: waURL, originalURL: resolvedArchive.sourceURL, revision: resolvedArchive.archivedAt.timeIntervalSince1970),
                poolKey: ReaderWebViewPoolKey(storyID: story.id, slot: .webArchive), backgroundColor: themeBackgroundUIColor,
                onLinkTapped: { handleReaderLinkTap($0) }, onFirstPaint: { markPainted(for: currentRenderKey) }
            )
        } else {
            ArticleOfflineFallbackView(
                story: story, isOfflineError: downloadFailedOffline,
                pdfSizeLimitMB: isOversizedPDF ? container.downloadSettings.maxPDFSizeMB : nil,
                onRetry: { Task { await downloadOnDemand() } }, onOpenSettings: { showSettingsSheet = true }, onOpenInBrowser: { openURL($0) }
            )
        }
    }

    func styledReaderWebView(archive resolvedArchive: ArchivedArticle, bodyHTML: String, dir: URL) -> some View {
        let styled = container.typography.wrapReaderHTML(
            metadata: ReaderArticleMetadata(
                title: resolvedArchive.extractedTitle, domain: story.domain,
                byline: resolvedArchive.byline ?? "by \(story.author)", excerpt: resolvedArchive.excerpt,
                readingMinutes: resolvedArchive.estimatedReadingMinutes, score: story.score, posterNoteHTML: story.textHTML
            ),
            bodyHTML: bodyHTML
        )
        return OfflineHTMLWebView(
            content: .readerHTML(html: styled, baseDirectory: dir), poolKey: ReaderWebViewPoolKey(storyID: story.id, slot: .reader),
            backgroundColor: themeBackgroundUIColor, onLinkTapped: { handleReaderLinkTap($0) },
            onImageTapped: { expandedImage = $0 }, onFirstPaint: { markPainted(for: currentRenderKey) }
        )
    }

    func renderedSelfTextView(_ selfText: String) -> some View {
        let styled = container.typography.wrapReaderHTML(
            metadata: ReaderArticleMetadata(title: story.title, domain: story.domain ?? "Hacker News", byline: "by \(story.author)", score: story.score),
            bodyHTML: selfText
        )
        return OfflineHTMLWebView(
            content: .readerHTML(html: styled, baseDirectory: activeDirectory), poolKey: ReaderWebViewPoolKey(storyID: story.id, slot: .reader),
            backgroundColor: themeBackgroundUIColor, onLinkTapped: { handleReaderLinkTap($0) }, onFirstPaint: { markPainted(for: currentRenderKey) }
        )
    }

    func markPainted(for targetKey: String) {
        guard visibleRenderKey != targetKey else { ReaderWebViewPool.shared.activeVisibleRenderKey = targetKey; return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(20))
            guard currentRenderKey == targetKey else { return }
            visibleRenderKey = targetKey; ReaderWebViewPool.shared.activeVisibleRenderKey = targetKey
        }
    }
    func loadOrDownloadOnTheFly() async {
        let targetStoryID = story.id
        currentStatus = story.offlineStatus
        downloadFailedOffline = false
        embeddedLinks = EmbeddedLinkExtractor.extractArticleLinks(from: story.textHTML, excluding: story.url)

        let syncArchive = try? await container.repository.fetchArchive(storyID: targetStoryID)
        guard !Task.isCancelled, story.id == targetStoryID else { return }
        let dir = container.fileStore.storyDirectoryURL(for: targetStoryID)
        let validArchive = Self.archiveHasLocalFile(syncArchive, in: dir, allowPlainTextFallback: !container.isOnline) ? syncArchive : nil
        archive = validArchive
        storyDirectory = dir
        if validArchive == nil && Self.canShowLiveWebPreview(for: story, isOnline: container.isOnline) {
            liveWebStoryID = targetStoryID
            hasWebArchive = true
            viewMode = .webArchive
        } else {
            liveWebStoryID = nil
            selectDefaultViewMode(for: validArchive)
        }
        await syncLoadedStoryStatus(validArchive: validArchive, targetStoryID: targetStoryID)

        await refreshEmbeddedArchives()
        guard !Task.isCancelled, story.id == targetStoryID else { return }
        try? await container.repository.markRead(storyID: targetStoryID)
        container.schedulePredictivePrefetch(afterReading: story)
        await resolveMissingArchive(targetStoryID: targetStoryID)
        guard !Task.isCancelled, story.id == targetStoryID else { return }
        checkedStoryID = targetStoryID
    }

    func syncLoadedStoryStatus(validArchive: ArchivedArticle?, targetStoryID: Int) async {
        if let validArchive {
            checkedStoryID = targetStoryID
            if !story.offlineStatus.isAvailableOffline {
                let repaired: OfflineStatus = validArchive.pdfPath != nil
                    ? .pdfCached : (validArchive.webArchivePath != nil ? .webArchiveCached : .readerCached)
                try? await container.repository.updateOfflineStatus(storyID: targetStoryID, status: repaired)
                container.notifyLibraryChanged()
            }
        } else if story.url == nil {
            checkedStoryID = targetStoryID
            if !story.offlineStatus.isAvailableOffline {
                try? await container.repository.updateOfflineStatus(storyID: targetStoryID, status: .readerCached)
                container.notifyLibraryChanged()
            }
        } else {
            visibleRenderKey = nil
        }
    }

    func resolveMissingArchive(targetStoryID: Int) async {
        if archive == nil, let offlineStatus = await container.syncCoordinator.processStagedStoryIfPresent(story, settings: container.downloadSettings) {
            guard !Task.isCancelled, story.id == targetStoryID else { return }
            currentStatus = offlineStatus; archive = try? await container.repository.fetchArchive(storyID: targetStoryID)
            selectDefaultViewMode(for: archive); container.notifyLibraryChanged()
        }
        if archive == nil, let freshlyCached = try? await container.repository.fetchArchive(storyID: targetStoryID) {
            guard !Task.isCancelled, story.id == targetStoryID else { return }
            if Self.archiveHasLocalFile(freshlyCached, in: container.fileStore.storyDirectoryURL(for: targetStoryID), allowPlainTextFallback: !container.isOnline) {
                archive = freshlyCached; selectDefaultViewMode(for: freshlyCached)
            }
        }
        if archive == nil, story.url != nil { await downloadOnDemand() } else if !embeddedLinks.isEmpty { await prefetchMissingEmbeddedLinks() }
    }

    func reloadCachedArchiveIfAvailable() {
        let dir = container.fileStore.storyDirectoryURL(for: story.id)
        guard let freshlyCached = container.repository.fetchArchiveSync(storyID: story.id),
              Self.archiveHasLocalFile(freshlyCached, in: dir, allowPlainTextFallback: !container.isOnline) else { return }
        guard archive?.storyID != story.id || archive?.archivedAt != freshlyCached.archivedAt else { return }
        archive = freshlyCached; storyDirectory = dir; selectDefaultViewMode(for: freshlyCached); checkedStoryID = story.id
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

    func downloadOnDemand() async {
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
        defer { isDownloading = false }

        ReaderWebViewPool.shared.invalidate(for: targetStoryID)
        container.ensureStoryDownloadStarted(story, force: true)
        if let inFlight = container.inFlightStoryTasks[targetStoryID] { await inFlight.value }
        guard !Task.isCancelled, story.id == targetStoryID else { return }
        let refreshedStory = try? await container.repository.fetchStory(id: targetStoryID)
        let fetchedArchive = try? await container.repository.fetchArchive(storyID: targetStoryID)
        let dir = (try? await container.fileStore.storyDirectory(for: targetStoryID)) ?? container.fileStore.storyDirectoryURL(for: targetStoryID)
        guard !Task.isCancelled, story.id == targetStoryID else { return }
        currentStatus = refreshedStory?.offlineStatus ?? story.offlineStatus
        archive = Self.archiveHasLocalFile(fetchedArchive, in: dir) ? fetchedArchive : nil
        storyDirectory = dir
        selectDefaultViewMode(for: archive)
        if archive == nil {
            if !container.isOnline { downloadFailedOffline = true }
            if currentStatus != .failed && currentStatus != .commentsOnlyPaywalled {
                currentStatus = .failed
                try? await container.repository.ensureStoryExists(story)
                try? await container.repository.updateOfflineStatus(storyID: targetStoryID, status: .failed)
                container.notifyLibraryChanged()
            }
        }
    }

    func handleReaderLinkTap(_ url: URL) {
        if let hnItemID = URLSanitizer.extractHackerNewsItemID(from: url) { container.navigateToStory(id: hnItemID, openComments: false) } else { openURL(url) }
    }

    func selectDefaultViewMode(for resolved: ArchivedArticle?) {
        let hasValidWeb = Self.existingWebArchiveURL(for: resolved, in: activeDirectory) != nil
        if liveWebStoryID == story.id && viewMode == .webArchive && resolved?.pdfPath == nil {
            hasWebArchive = hasValidWeb || Self.canShowLiveWebPreview(for: story, isOnline: container.isOnline)
            return
        }
        hasWebArchive = hasValidWeb
        if resolved?.pdfPath != nil { viewMode = .pdf } else if resolved?.readerHTMLPath != nil { viewMode = .reader } else { viewMode = hasValidWeb ? .webArchive : .reader }
    }
}
