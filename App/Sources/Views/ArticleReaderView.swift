import ArticleArchiver
import AudioReader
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
    var findController: ReaderFindController?
    var savedHighlightQuotes: [String] = []
    var targetHighlightQuote: String?
    var onDidScrollToHighlight: (() -> Void)?
    var onHighlightSelection: ((String) -> Void)?
    var onOpenComments: (() -> Void)?

    @Environment(AppContainer.self) var container
    @Environment(AudioReaderController.self) var audioReader
    @Environment(\.openURL) var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State var currentStatus: OfflineStatus = .notDownloaded
    @State var isDownloading = false
    @State var isProcessingStaged = false
    @State var downloadFailedOffline = false
    @State var checkedStoryID: Int?
    @State var visibleRenderKey: String?
    @State private var showSettingsSheet = false
    @State var tappedLinkURL: URL?
    @State private var expandedImage: ExpandedImageItem?
    @State var embeddedLinks: [URL] = []
    @State var embeddedArchives: [URL: ArchivedArticle] = [:]
    @State var liveWebStoryID: Int?
    @State var lockedLiveWebStoryID: Int?
    @State private var dismissedReadyPillStoryID: Int?
    @State var progressBox = ReaderProgressBox()
    @State var initialScrollProgress: Double = 0
    @State var savedPDFPage: Int?
    @State var scrollSaveTask: Task<Void, Never>?
    @State var activeStoryBox: ActiveStoryIDBox
    @State var onDemandDownloadTask: Task<Void, Never>?

    init(
        story: Story, viewMode: Binding<ReaderDisplayMode>, hasWebArchive: Binding<Bool>,
        archive: Binding<ArchivedArticle?>, storyDirectory: Binding<URL?>,
        findController: ReaderFindController? = nil, savedHighlightQuotes: [String] = [],
        targetHighlightQuote: String? = nil, onDidScrollToHighlight: (() -> Void)? = nil,
        onHighlightSelection: ((String) -> Void)? = nil, onOpenComments: (() -> Void)? = nil
    ) {
        self.story = story; self._viewMode = viewMode; self._hasWebArchive = hasWebArchive
        self._archive = archive; self._storyDirectory = storyDirectory
        self.findController = findController; self.savedHighlightQuotes = savedHighlightQuotes
        self.targetHighlightQuote = targetHighlightQuote; self.onDidScrollToHighlight = onDidScrollToHighlight
        self.onHighlightSelection = onHighlightSelection; self.onOpenComments = onOpenComments
        let initialKey = "\(story.id)-\(viewMode.wrappedValue.rawValue)"
        let isSameUnfold = ReaderWebViewPool.shared.activeVisibleRenderKey == initialKey
        self._visibleRenderKey = State(initialValue: isSameUnfold ? initialKey : nil)
        self._activeStoryBox = State(initialValue: ActiveStoryIDBox(currentID: story.id))
    }

    private var activeArchive: ArchivedArticle? {
        let dir = activeDirectory; let allowText = !container.isOnline
        if let archive, archive.storyID == story.id, Self.archiveHasLocalFile(archive, in: dir, allowPlainTextFallback: allowText) { return archive }
        let fetched = container.repository.fetchArchiveSync(storyID: story.id)
        return Self.archiveHasLocalFile(fetched, in: dir, allowPlainTextFallback: allowText) ? fetched : nil
    }

    var activeDirectory: URL {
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
        let dir = activeDirectory
        return viewMode == .webArchive && story.url != nil && activeArchive?.pdfPath == nil
            && (liveWebStoryID == story.id
                || (activeArchive == nil && Self.canShowLiveWebPreview(for: story, isOnline: container.isOnline, in: dir)))
    }
    private var fadeInWatchdogKey: String { "\(currentRenderKey)-\(isShowingLiveWeb)" }
    private var isOversizedPDF: Bool { story.url?.pathExtension.lowercased() == "pdf" && currentStatus == .commentsOnlyPaywalled && activeArchive == nil }
    private var readerExtraBottomInset: CGFloat { audioReader.isPlayerVisible ? 184 : 0 }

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
        .overlay(alignment: .top) {
            ReaderTopProgressOverlay(
                progressBox: progressBox,
                isVisible: viewMode == .reader,
                reduceMotion: reduceMotion
            )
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
        .onChange(of: story.id) { _, newID in
            activeStoryBox.currentID = newID
            onDemandDownloadTask?.cancel()
            onDemandDownloadTask = nil
            if visibleRenderKey != currentRenderKey { visibleRenderKey = nil }
            if liveWebStoryID != newID { liveWebStoryID = nil }
            if lockedLiveWebStoryID != newID { lockedLiveWebStoryID = nil }
        }
        .onDisappear {
            onDemandDownloadTask?.cancel()
            onDemandDownloadTask = nil
        }
        .onChange(of: viewMode) { _, newMode in
            if visibleRenderKey != currentRenderKey { visibleRenderKey = nil }
            if newMode == .reader && activeArchive != nil {
                liveWebStoryID = nil
                lockedLiveWebStoryID = nil
            }
        }
        .onChange(of: container.libraryRevision) { _, _ in reloadCachedArchiveIfAvailable() }
        .onChange(of: stageBox.stage) { _, newStage in if newStage == nil { reloadCachedArchiveIfAvailable() } }
    }

    @ViewBuilder
    private var readerBody: some View {
        let resolvedArchive = activeArchive
        let showLiveWeb = isShowingLiveWeb
        let dir = activeDirectory
        let stagedRawURL = Self.existingStagedRawHTMLURL(in: dir)
        let isStillLoading = !showLiveWeb && resolvedArchive == nil
            && (isDownloading || isProcessingStaged || stageBox.stage != nil || (checkedStoryID != story.id && story.url != nil))

        ZStack(alignment: .bottom) {
            if showLiveWeb, let articleURL = story.url {
                let isLockedToLiveWeb = lockedLiveWebStoryID == story.id
                let offlineWebContent: OfflineHTMLWebView.Content? = {
                    guard !isLockedToLiveWeb else { return nil }
                    if let resolvedArchive, let waURL = Self.existingWebArchiveURL(for: resolvedArchive, in: dir) {
                        return .webArchive(
                            fileURL: waURL,
                            originalURL: resolvedArchive.sourceURL,
                            revision: resolvedArchive.archivedAt.timeIntervalSince1970
                        )
                    }
                    if let stagedRawURL {
                        return .stagedRawHTML(fileURL: stagedRawURL, originalURL: articleURL)
                    }
                    return nil
                }()
                if let offlineWebContent {
                    OfflineHTMLWebView(
                        content: offlineWebContent,
                        poolKey: ReaderWebViewPoolKey(storyID: story.id, slot: .webArchive),
                        backgroundColor: themeBackgroundUIColor,
                        extraBottomInset: readerExtraBottomInset,
                        findController: findController,
                        onLinkTapped: { handleReaderLinkTap($0) },
                        onFirstPaint: { markPainted(for: currentRenderKey) }
                    ).opacity(isAwaitingFadeIn ? 0 : 1)
                } else {
                    OfflineHTMLWebView(
                        content: .liveURL(url: articleURL),
                        poolKey: ReaderWebViewPoolKey(storyID: story.id, slot: .liveWeb),
                        backgroundColor: themeBackgroundUIColor,
                        extraBottomInset: readerExtraBottomInset,
                        findController: findController,
                        onLinkTapped: { handleReaderLinkTap($0) },
                        onFirstPaint: { markPainted(for: currentRenderKey) }
                    ).opacity(isAwaitingFadeIn ? 0 : 1)
                }
                let hasReadyReader = resolvedArchive?.readerHTMLPath != nil
                let isActivelyProcessing = resolvedArchive == nil && (isDownloading || isProcessingStaged || stageBox.stage != nil || stagedRawURL != nil)
                if dismissedReadyPillStoryID != story.id, hasReadyReader || isActivelyProcessing {
                    LiveWebPreviewPill(
                        isReaderReady: hasReadyReader, statusText: loadingStatusText,
                        onSwitchToReader: { liveWebStoryID = nil; lockedLiveWebStoryID = nil; viewMode = .reader },
                        onDismiss: { dismissedReadyPillStoryID = story.id }
                    ).padding(.bottom, audioReader.isPlayerVisible ? 192 : 16).transition(.move(edge: .bottom).combined(with: .opacity))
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
                        onRetry: { triggerTrackedDownloadOnDemand() },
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
        if isProcessingStaged || currentStatus == .stagedPendingProcessing {
            return "Processing..."
        }
        switch stageBox.stage {
        case .downloadedPendingProcessing, .processing: return "Processing..."
        case .downloading, nil: return "Downloading..."
        }
    }
}

private extension ArticleReaderView {
    @ViewBuilder
    func renderedArchiveView(_ resolvedArchive: ArchivedArticle) -> some View {
        let dir = activeDirectory
        switch viewMode {
        case .pdf:
            if let pdfPath = resolvedArchive.pdfPath {
                let targetPage = story.url.flatMap(URLSanitizer.extractPDFPageNumber) ?? savedPDFPage
                PDFKitView(
                    fileURL: dir.appendingPathComponent(pdfPath),
                    initialPage: targetPage,
                    extraBottomInset: readerExtraBottomInset,
                    findController: findController,
                    onPageChanged: { persistPDFPage($0) }
                )
            } else { renderedReaderArchive(resolvedArchive, dir: dir) }
        case .webArchive:
            if let waURL = Self.existingWebArchiveURL(for: resolvedArchive, in: dir) {
                OfflineHTMLWebView(
                    content: .webArchive(fileURL: waURL, originalURL: resolvedArchive.sourceURL, revision: resolvedArchive.archivedAt.timeIntervalSince1970),
                    poolKey: ReaderWebViewPoolKey(storyID: story.id, slot: .webArchive), backgroundColor: themeBackgroundUIColor,
                    extraBottomInset: readerExtraBottomInset, findController: findController,
                    onLinkTapped: { handleReaderLinkTap($0) }, onFirstPaint: { markPainted(for: currentRenderKey) }
                )
            } else { renderedReaderArchive(resolvedArchive, dir: dir) }
        case .reader:
            renderedReaderArchive(resolvedArchive, dir: dir)
        }
    }

    @ViewBuilder
    func renderedReaderArchive(_ resolvedArchive: ArchivedArticle, dir: URL) -> some View {
        let diskHTML = resolvedArchive.readerHTMLPath.flatMap { try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }
        let hasWebArchiveCopy = Self.existingWebArchiveURL(for: resolvedArchive, in: dir) != nil
        if let rawHTML = diskHTML, Self.hasVisibleReaderContent(rawHTML) {
            styledReaderWebView(archive: resolvedArchive, bodyHTML: rawHTML, dir: dir)
        } else if resolvedArchive.readerHTMLPath != nil || (!container.isOnline && !hasWebArchiveCopy),
                  !resolvedArchive.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let escaped = resolvedArchive.plainText
                .replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            let fallbackHTML = escaped.components(separatedBy: "\n\n").map { "<p>\($0)</p>" }.joined()
            styledReaderWebView(archive: resolvedArchive, bodyHTML: fallbackHTML, dir: dir)
        } else {
            ArticleOfflineFallbackView(
                story: story, isOfflineError: downloadFailedOffline,
                pdfSizeLimitMB: isOversizedPDF ? container.downloadSettings.maxPDFSizeMB : nil,
                onSwitchToWebView: hasWebArchiveCopy ? { viewMode = .webArchive } : nil,
                onRetry: { triggerTrackedDownloadOnDemand() },
                onOpenSettings: { showSettingsSheet = true },
                onOpenInBrowser: { openURL($0) }
            )
            .onAppear { markPainted(for: currentRenderKey) }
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
            content: .readerHTML(html: styled, baseDirectory: dir, bodyKey: "story-\(story.id)"),
            poolKey: ReaderWebViewPoolKey(storyID: story.id, slot: .reader),
            backgroundColor: themeBackgroundUIColor,
            themeCSS: ReaderStylesheet.css(for: container.typography),
            savedHighlightQuotes: savedHighlightQuotes,
            targetHighlightQuote: targetHighlightQuote,
            initialScrollProgress: initialScrollProgress,
            extraBottomInset: readerExtraBottomInset,
            findController: findController,
            onLinkTapped: { handleReaderLinkTap($0) },
            onImageTapped: { expandedImage = $0 },
            onHighlightSelection: onHighlightSelection,
            onScrollProgressChanged: { handleScrollProgress($0) },
            onDidScrollToHighlight: onDidScrollToHighlight,
            onFirstPaint: { markPainted(for: currentRenderKey) }
        )
    }

    func renderedSelfTextView(_ selfText: String) -> some View {
        let sanitizedSelfHTML = ReaderTypographySettings.sanitizeInlineHNHTML(selfText)
        let styled = container.typography.wrapReaderHTML(
            metadata: ReaderArticleMetadata(title: story.title, domain: story.domain ?? "Hacker News", byline: "by \(story.author)", score: story.score),
            bodyHTML: sanitizedSelfHTML
        )
        return OfflineHTMLWebView(
            content: .readerHTML(html: styled, baseDirectory: activeDirectory, bodyKey: "self-\(story.id)"),
            poolKey: ReaderWebViewPoolKey(storyID: story.id, slot: .reader),
            backgroundColor: themeBackgroundUIColor,
            themeCSS: ReaderStylesheet.css(for: container.typography),
            savedHighlightQuotes: savedHighlightQuotes,
            targetHighlightQuote: targetHighlightQuote,
            initialScrollProgress: initialScrollProgress,
            extraBottomInset: readerExtraBottomInset,
            findController: findController,
            onLinkTapped: { handleReaderLinkTap($0) },
            onHighlightSelection: onHighlightSelection,
            onScrollProgressChanged: { handleScrollProgress($0) },
            onDidScrollToHighlight: onDidScrollToHighlight,
            onFirstPaint: { markPainted(for: currentRenderKey) }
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
}
