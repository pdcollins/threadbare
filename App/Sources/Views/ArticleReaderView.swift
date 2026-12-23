import ArticleArchiver
import AudioReader
import ExportKit
import HNCore
import OfflineStorage
import SwiftUI

private enum ReaderDisplayMode: String, CaseIterable, Identifiable {
    case reader = "Reader"
    case webArchive = "Full Page"
    case pdf = "PDF"
    var id: String { rawValue }
}

struct ArticleReaderView: View {
    let story: Story
    let comments: [Comment]

    @Environment(AppContainer.self) private var container
    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.openURL) private var openURL

    @State private var archive: ArchivedArticle?
    @State private var storyDirectory: URL?
    @State private var currentStatus: OfflineStatus = .notDownloaded
    @State private var viewMode: ReaderDisplayMode = .reader
    @State private var epubURL: URL?
    @State private var markdownExportText: String = ""
    @State private var isDownloading = false
    @State private var isPolishingOffline = false
    @State private var downloadFailedOffline = false
    @State private var showThemeSheet = false
    @State private var showHighlightSheet = false
    @State private var tappedLinkURL: URL?
    @State private var safariSheetURL: URL?
    @State private var expandedImage: ExpandedImageItem?
    @State private var embeddedLinks: [URL] = []
    @State private var embeddedArchives: [URL: ArchivedArticle] = [:]

    private var cachedPDFURL: URL? {
        guard let pdfPath = archive?.pdfPath, let dir = storyDirectory else { return nil }
        return dir.appendingPathComponent(pdfPath)
    }

    var body: some View {
        VStack(spacing: 0) {
            if currentStatus == .commentsOnlyPaywalled && story.url != nil && archive == nil {
                paywallBanner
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
        .toolbar {
            if story.url != nil {
                ToolbarItem(placement: .principal) {
                    Picker("Mode", selection: $viewMode) {
                        Text("Reader").tag(ReaderDisplayMode.reader)
                        Text("Full Page").tag(ReaderDisplayMode.webArchive)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 190)
                    .disabled(archive?.webArchivePath == nil)
                }
            }
            ToolbarItemGroup(placement: .secondaryAction) {
                readerMenuActions
            }
        }
        .sheet(isPresented: $showThemeSheet) { ReaderThemeSheet() }
        .sheet(isPresented: $showHighlightSheet) {
            HighlightComposerSheet(storyID: story.id) { await refreshMarkdownExport() }
        }
        .sheet(item: $tappedLinkURL) { linkURL in LinkedArticleReaderSheet(url: linkURL) }
        .sheet(item: $safariSheetURL) { url in SafariSheetView(url: url).ignoresSafeArea() }
        .fullScreenCover(item: $expandedImage) { imageItem in ImageLightboxView(item: imageItem) }
        .task(id: story.id) { await loadOrDownloadOnTheFly() }
    }

    @ViewBuilder
    private var readerMenuActions: some View {
        Button {
            let text = archive?.plainText ?? story.textHTML ?? story.title
            audioReader.play(storyTitle: story.title, plainText: text)
        } label: { Label("Listen Offline", systemImage: "headphones") }

        Button {
            let text = archive?.plainText ?? story.textHTML ?? story.title
            audioReader.enqueue(storyTitle: story.title, plainText: text)
        } label: { Label("Add to Audio Queue", systemImage: "text.badge.plus") }

        Button { showThemeSheet = true } label: { Label("Typography & Theme", systemImage: "textformat.size") }
        Button { showHighlightSheet = true } label: { Label("Save Highlight / Note", systemImage: "highlighter") }

        if let pdfURL = cachedPDFURL {
            ShareLink(item: pdfURL) { Label("Send PDF to Apple Books", systemImage: "book") }
        } else if let epubURL {
            ShareLink(item: epubURL) { Label("Send EPUB to Apple Books", systemImage: "book") }
        } else {
            Button { Task { await prepareEPUB() } } label: { Label("Export to Apple Books (EPUB)", systemImage: "book") }
        }

        ShareLink(item: markdownExportText) { Label("Export as Markdown", systemImage: "doc.plaintext") }

        if archive != nil && ArticleIntelligenceCleaner.availability.isAvailable {
            Button {
                Task { await polishOfflineWithIntelligence() }
            } label: {
                Label(
                    isPolishingOffline ? "Processing Offline..." : "Process Offline with Apple Intelligence",
                    systemImage: "sparkles"
                )
            }
            .disabled(isPolishingOffline)
        }

        if let articleURL = story.url {
            Button { Task { await downloadOnDemand() } } label: {
                Label(archive == nil ? "Download for Offline" : "Re-extract Clean Reader", systemImage: "arrow.down.circle")
            }
            Button { safariSheetURL = articleURL } label: { Label("Open Original in In-App Safari", systemImage: "safari") }
        }
        Button { openURL(story.hackerNewsWebURL) } label: { Label("Open on HN to Vote / Reply", systemImage: "arrow.up.right.square") }
    }

    private var paywallBanner: some View {
        ArticlePaywallBanner(articleURL: story.url) { safariSheetURL = $0 }
    }

    @ViewBuilder
    private var readerBody: some View {
        if let archive, let dir = storyDirectory {
            switch viewMode {
            case .pdf:
                if let pdfPath = archive.pdfPath {
                    PDFKitView(fileURL: dir.appendingPathComponent(pdfPath))
                }
            case .webArchive:
                if let waPath = archive.webArchivePath {
                    OfflineHTMLWebView(
                        content: .webArchive(fileURL: dir.appendingPathComponent(waPath), originalURL: archive.sourceURL),
                        onLinkTapped: { tappedLinkURL = $0 }
                    )
                }
            case .reader:
                if let htmlPath = archive.readerHTMLPath,
                   let rawHTML = try? String(contentsOf: dir.appendingPathComponent(htmlPath), encoding: .utf8) {
                    let styled = container.typography.wrapReaderHTML(
                        metadata: ReaderArticleMetadata(
                            title: archive.extractedTitle,
                            domain: story.domain,
                            byline: archive.byline ?? "by \(story.author)",
                            excerpt: archive.excerpt,
                            readingMinutes: archive.estimatedReadingMinutes,
                            score: story.score,
                            posterNoteHTML: story.textHTML
                        ),
                        bodyHTML: rawHTML
                    )
                    OfflineHTMLWebView(
                        content: .readerHTML(html: styled, baseDirectory: dir),
                        onLinkTapped: { handleReaderLinkTap($0) },
                        onImageTapped: { expandedImage = $0 }
                    )
                }
            }
        } else if isDownloading {
            ArticleEditorialLoadingView(story: story)
        } else if let selfText = story.textHTML, !selfText.isEmpty {
            let styled = container.typography.wrapReaderHTML(
                metadata: ReaderArticleMetadata(
                    title: story.title,
                    domain: story.domain ?? "Hacker News",
                    byline: "by \(story.author)",
                    score: story.score
                ),
                bodyHTML: selfText
            )
            OfflineHTMLWebView(
                content: .readerHTML(html: styled, baseDirectory: storyDirectory ?? FileManager.default.temporaryDirectory),
                onLinkTapped: { tappedLinkURL = $0 }
            )
        } else {
            ArticleOfflineFallbackView(
                story: story,
                isOfflineError: downloadFailedOffline,
                onRetry: { Task { await downloadOnDemand() } },
                onOpenSafari: { safariSheetURL = $0 }
            )
        }
    }
}

private extension ArticleReaderView {
    func loadOrDownloadOnTheFly() async {
        currentStatus = story.offlineStatus
        epubURL = nil
        downloadFailedOffline = false
        embeddedLinks = EmbeddedLinkExtractor.extractArticleLinks(from: story.textHTML, excluding: story.url)
        archive = try? await container.repository.fetchArchive(storyID: story.id)
        storyDirectory = try? await container.fileStore.storyDirectory(for: story.id)
        selectDefaultViewMode()
        await refreshEmbeddedArchives()
        await refreshMarkdownExport()
        try? await container.repository.markRead(storyID: story.id)
        container.schedulePredictivePrefetch(afterReading: story)

        if archive == nil,
           let offlineStatus = await container.syncCoordinator.processStagedStoryIfPresent(
               story,
               settings: container.downloadSettings
           ) {
            currentStatus = offlineStatus
            archive = try? await container.repository.fetchArchive(storyID: story.id)
            selectDefaultViewMode()
            container.notifyLibraryChanged()
        }

        if archive == nil, story.url != nil {
            await downloadOnDemand()
        } else if !embeddedLinks.isEmpty {
            await prefetchMissingEmbeddedLinks()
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
            selectDefaultViewMode()
            container.notifyLibraryChanged()
        } catch {
            downloadFailedOffline = true
        }
    }

    func polishOfflineWithIntelligence() async {
        guard !isPolishingOffline else { return }
        isPolishingOffline = true
        defer { isPolishingOffline = false }
        if let polished = await container.polishCachedArticleOffline(storyID: story.id) {
            archive = polished
        }
    }

    func handleReaderLinkTap(_ url: URL) {
        let host = url.host?.lowercased() ?? ""
        let openDirectlyInSafari = url == story.url
            || ["youtube.com", "youtu.be", "vimeo.com", "x.com", "twitter.com", "codepen.io", "observablehq.com", "figma.com"]
                .contains { host.contains($0) }
        if openDirectlyInSafari {
            safariSheetURL = url
        } else {
            tappedLinkURL = url
        }
    }

    func selectDefaultViewMode() {
        if archive?.pdfPath != nil {
            viewMode = .pdf
        } else if archive?.readerHTMLPath != nil {
            viewMode = .reader
        } else if archive?.webArchivePath != nil {
            viewMode = .webArchive
        }
    }

    func prepareEPUB() async {
        let html: String
        if let archive, let dir = storyDirectory, let path = archive.readerHTMLPath,
           let cached = try? String(contentsOf: dir.appendingPathComponent(path), encoding: .utf8) {
            html = cached
        } else {
            html = story.textHTML ?? "<p>Offline article</p>"
        }
        epubURL = try? EPUBBuilder().buildEPUB(
            story: story,
            articleHTML: html,
            comments: comments,
            mediaDirectory: storyDirectory,
            outputDirectory: FileManager.default.temporaryDirectory
        )
    }

    func refreshMarkdownExport() async {
        let storyHighlights = (try? await container.repository.fetchHighlights(storyID: story.id)) ?? []
        markdownExportText = MarkdownExporter().exportNotes(story: story, highlights: storyHighlights)
    }
}
