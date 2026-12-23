import ArticleArchiver
import HNCore
import OfflineStorage
import SwiftUI
import UIKit

enum ReaderDisplayMode: String, CaseIterable, Identifiable {
    case reader = "Reader"
    case webArchive = "Full Page"
    case pdf = "PDF"
    var id: String { rawValue }
}

struct ArticleReaderView: View {
    let story: Story
    @Binding var viewMode: ReaderDisplayMode
    @Binding var hasWebArchive: Bool
    @Binding var archive: ArchivedArticle?
    @Binding var storyDirectory: URL?

    @Environment(AppContainer.self) private var container
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var currentStatus: OfflineStatus = .notDownloaded
    @State private var isDownloading = false
    @State private var downloadFailedOffline = false
    @State private var checkedStoryID: Int?
    @State private var didShowLoadingForStoryID: Int?
    @State private var paintedStoryID: Int?
    @State private var tappedLinkURL: URL?
    @State private var expandedImage: ExpandedImageItem?
    @State private var embeddedLinks: [URL] = []
    @State private var embeddedArchives: [URL: ArchivedArticle] = [:]

    /// Synchronously resolves cached archive on Frame 0 so switching cached articles or unfolding
    /// iPhone Duo NEVER flashes a loading or fallback screen before `.task` runs.
    private var activeArchive: ArchivedArticle? {
        if let archive, archive.storyID == story.id {
            return archive
        }
        return container.repository.fetchArchiveSync(storyID: story.id)
    }

    private var activeDirectory: URL {
        if let storyDirectory, archive?.storyID == story.id {
            return storyDirectory
        }
        return container.fileStore.storyDirectoryURL(for: story.id)
    }

    private var themeBackgroundUIColor: UIColor {
        if let swiftUIColor = container.typography.theme.swiftUIBackgroundColor {
            return UIColor(swiftUIColor)
        }
        return .systemBackground
    }

    private var stageBox: StoryStageBox {
        container.stageAnimator.box(for: story.id)
    }

    private var isAwaitingFirstPaintCrossfade: Bool {
        didShowLoadingForStoryID == story.id && paintedStoryID != story.id && viewMode != .pdf
    }

    var body: some View {
        VStack(spacing: 0) {
            if currentStatus == .commentsOnlyPaywalled && story.url != nil && activeArchive == nil {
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
        .sheet(item: $tappedLinkURL) { linkURL in LinkedArticleReaderSheet(url: linkURL) }
        .fullScreenCover(item: $expandedImage) { imageItem in ImageLightboxView(item: imageItem) }
        .task(id: story.id) { await loadOrDownloadOnTheFly() }
        .onChange(of: container.libraryRevision) { _, _ in
            reloadCachedArchiveIfAvailable()
        }
        .onChange(of: stageBox.stage) { _, newStage in
            if newStage == nil {
                reloadCachedArchiveIfAvailable()
            }
        }
    }

    @ViewBuilder
    private var readerBody: some View {
        let resolvedArchive = activeArchive
        let showLoadingOverlay = (resolvedArchive == nil && (isDownloading || stageBox.stage != nil || (checkedStoryID != story.id && story.url != nil)))
            || (resolvedArchive != nil && isAwaitingFirstPaintCrossfade)

        ZStack {
            if let resolvedArchive {
                renderedArchiveView(resolvedArchive)
                    .opacity(isAwaitingFirstPaintCrossfade ? 0 : 1)
            } else if let selfText = story.textHTML, !selfText.isEmpty {
                renderedSelfTextView(selfText)
            } else if !showLoadingOverlay && checkedStoryID == story.id {
                ArticleOfflineFallbackView(
                    story: story,
                    isOfflineError: downloadFailedOffline,
                    onRetry: { Task { await downloadOnDemand() } },
                    onOpenInBrowser: { openURL($0) }
                )
                .transition(.opacity)
            }

            if showLoadingOverlay {
                ArticleEditorialLoadingView(story: story, statusText: loadingStatusText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(container.typography.theme.swiftUIBackgroundColor ?? Color(.systemBackground))
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: showLoadingOverlay)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: paintedStoryID)
    }

    private var loadingStatusText: String {
        switch stageBox.stage {
        case .downloadedPendingProcessing, .processing:
            return "Processing clean article & images..."
        case .downloading:
            return "Downloading article & images..."
        case nil:
            return "Fetching clean article & images..."
        }
    }

    @ViewBuilder
    private func renderedArchiveView(_ resolvedArchive: ArchivedArticle) -> some View {
        let dir = activeDirectory
        switch viewMode {
        case .pdf:
            if let pdfPath = resolvedArchive.pdfPath {
                PDFKitView(fileURL: dir.appendingPathComponent(pdfPath))
            }
        case .webArchive:
            if let waPath = resolvedArchive.webArchivePath {
                OfflineHTMLWebView(
                    content: .webArchive(fileURL: dir.appendingPathComponent(waPath), originalURL: resolvedArchive.sourceURL),
                    poolKey: story.id,
                    backgroundColor: themeBackgroundUIColor,
                    onLinkTapped: { tappedLinkURL = $0 },
                    onFirstPaint: { markPainted() }
                )
            }
        case .reader:
            if let htmlPath = resolvedArchive.readerHTMLPath,
               let rawHTML = try? String(contentsOf: dir.appendingPathComponent(htmlPath), encoding: .utf8) {
                let styled = container.typography.wrapReaderHTML(
                    metadata: ReaderArticleMetadata(
                        title: resolvedArchive.extractedTitle,
                        domain: story.domain,
                        byline: resolvedArchive.byline ?? "by \(story.author)",
                        excerpt: resolvedArchive.excerpt,
                        readingMinutes: resolvedArchive.estimatedReadingMinutes,
                        score: story.score,
                        posterNoteHTML: story.textHTML
                    ),
                    bodyHTML: rawHTML
                )
                OfflineHTMLWebView(
                    content: .readerHTML(html: styled, baseDirectory: dir),
                    poolKey: story.id,
                    backgroundColor: themeBackgroundUIColor,
                    onLinkTapped: { handleReaderLinkTap($0) },
                    onImageTapped: { expandedImage = $0 },
                    onFirstPaint: { markPainted() }
                )
            }
        }
    }

    private func renderedSelfTextView(_ selfText: String) -> some View {
        let styled = container.typography.wrapReaderHTML(
            metadata: ReaderArticleMetadata(
                title: story.title,
                domain: story.domain ?? "Hacker News",
                byline: "by \(story.author)",
                score: story.score
            ),
            bodyHTML: selfText
        )
        return OfflineHTMLWebView(
            content: .readerHTML(html: styled, baseDirectory: activeDirectory),
            poolKey: story.id,
            backgroundColor: themeBackgroundUIColor,
            onLinkTapped: { tappedLinkURL = $0 }
        )
    }

    private func markPainted() {
        guard paintedStoryID != story.id else { return }
        paintedStoryID = story.id
    }
}

private extension ArticleReaderView {
    func loadOrDownloadOnTheFly() async {
        currentStatus = story.offlineStatus
        downloadFailedOffline = false
        embeddedLinks = EmbeddedLinkExtractor.extractArticleLinks(from: story.textHTML, excluding: story.url)

        let syncArchive = container.repository.fetchArchiveSync(storyID: story.id)
        let dir = container.fileStore.storyDirectoryURL(for: story.id)
        archive = syncArchive
        storyDirectory = dir
        selectDefaultViewMode(for: syncArchive)

        if syncArchive != nil {
            checkedStoryID = story.id
            paintedStoryID = story.id
            Task { _ = try? await container.repository.fetchArchive(storyID: story.id) }
        } else if story.url != nil {
            // Remember that we displayed the loading overlay so we smoothly crossfade when ready.
            didShowLoadingForStoryID = story.id
            paintedStoryID = nil
        }

        await refreshEmbeddedArchives()
        try? await container.repository.markRead(storyID: story.id)
        container.schedulePredictivePrefetch(afterReading: story)

        if archive == nil,
           let offlineStatus = await container.syncCoordinator.processStagedStoryIfPresent(
               story,
               settings: container.downloadSettings
           ) {
            currentStatus = offlineStatus
            archive = try? await container.repository.fetchArchive(storyID: story.id)
            selectDefaultViewMode(for: archive)
            container.scheduleLibraryRefresh()
        }

        if archive == nil, let freshlyCached = container.repository.fetchArchiveSync(storyID: story.id) {
            archive = freshlyCached
            selectDefaultViewMode(for: freshlyCached)
        }

        if archive == nil, story.url != nil {
            await downloadOnDemand()
        } else if !embeddedLinks.isEmpty {
            await prefetchMissingEmbeddedLinks()
        }
        checkedStoryID = story.id
    }

    func reloadCachedArchiveIfAvailable() {
        guard archive?.storyID != story.id else { return }
        if let freshlyCached = container.repository.fetchArchiveSync(storyID: story.id) {
            archive = freshlyCached
            storyDirectory = container.fileStore.storyDirectoryURL(for: story.id)
            selectDefaultViewMode(for: freshlyCached)
            checkedStoryID = story.id
        }
    }

    func refreshEmbeddedArchives() async {
        var found: [URL: ArchivedArticle] = [:]
        for link in embeddedLinks {
            let syntheticID = URLSanitizer.stableSyntheticID(for: link)
            if let cached = try? await container.repository.fetchArchive(storyID: syntheticID) {
                found[link] = cached
            }
        }
        embeddedArchives = found
    }

    func prefetchMissingEmbeddedLinks() async {
        guard embeddedArchives.count < embeddedLinks.count else { return }
        var interactiveSettings = container.downloadSettings
        interactiveSettings.wifiOnly = false
        interactiveSettings.respectLowDataMode = false
        interactiveSettings.includeComments = true
        await container.syncCoordinator.archiveEmbeddedLinks(in: story, settings: interactiveSettings)
        await refreshEmbeddedArchives()
    }

    func downloadOnDemand() async {
        guard !isDownloading else { return }
        isDownloading = true
        downloadFailedOffline = false
        defer { isDownloading = false }

        var interactiveSettings = container.downloadSettings
        interactiveSettings.wifiOnly = false
        interactiveSettings.respectLowDataMode = false
        interactiveSettings.includeComments = true

        do {
            let status = try await container.syncCoordinator.archiveSingleStory(story, settings: interactiveSettings)
            currentStatus = status
            archive = try? await container.repository.fetchArchive(storyID: story.id)
            storyDirectory = try? await container.fileStore.storyDirectory(for: story.id)
            selectDefaultViewMode(for: archive)
            container.scheduleLibraryRefresh()
        } catch {
            downloadFailedOffline = true
        }
    }

    func handleReaderLinkTap(_ url: URL) {
        let host = url.host?.lowercased() ?? ""
        let openExternally = url == story.url
            || ["youtube.com", "youtu.be", "vimeo.com", "x.com", "twitter.com", "codepen.io", "observablehq.com", "figma.com"]
                .contains { host.contains($0) }
        if openExternally {
            openURL(url)
        } else {
            tappedLinkURL = url
        }
    }

    func selectDefaultViewMode(for resolved: ArchivedArticle?) {
        hasWebArchive = resolved?.webArchivePath != nil
        if resolved?.pdfPath != nil {
            viewMode = .pdf
        } else if resolved?.readerHTMLPath != nil {
            viewMode = .reader
        } else if resolved?.webArchivePath != nil {
            viewMode = .webArchive
        } else {
            viewMode = .reader
        }
    }
}
