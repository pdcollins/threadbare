import ArticleArchiver
import HNCore
import SafariServices
import SwiftUI

struct SafariSheetView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

/// Rips any tapped external link into Threadbare's Apple News-style editorial Reader,
/// loading instantly from SQLite/disk if already cached offline (e.g. embedded HN post links),
/// and caching on the fly if fetched online.
struct LinkedArticleReaderSheet: View {
    let url: URL

    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var archive: ArchivedArticle?
    @State private var directory: URL?
    @State private var isLoading = true
    @State private var fallbackToSafari = false
    @State private var nestedLinkURL: URL?
    @State private var expandedImage: ExpandedImageItem?

    private var syntheticStoryID: Int {
        URLSanitizer.stableSyntheticID(for: url)
    }

    private var cleanHost: String {
        url.host?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression) ?? "Article"
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    VStack(spacing: 14) {
                        ProgressView()
                            .controlSize(.large)
                        Text(cleanHost.uppercased())
                            .font(.caption.bold())
                            .foregroundStyle(.orange)
                        Text("Extracting clean article & images...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let archive, let dir = directory {
                    if let pdfPath = archive.pdfPath {
                        PDFKitView(fileURL: dir.appendingPathComponent(pdfPath))
                    } else if let htmlPath = archive.readerHTMLPath,
                              let rawHTML = try? String(contentsOf: dir.appendingPathComponent(htmlPath), encoding: .utf8) {
                        let styled = container.typography.wrapReaderHTML(
                            metadata: ReaderArticleMetadata(
                                title: archive.extractedTitle,
                                domain: cleanHost,
                                byline: archive.byline,
                                excerpt: archive.excerpt,
                                readingMinutes: archive.estimatedReadingMinutes
                            ),
                            bodyHTML: rawHTML
                        )
                        OfflineHTMLWebView(
                            content: .readerHTML(html: styled, baseDirectory: dir),
                            onLinkTapped: { tapped in nestedLinkURL = tapped },
                            onImageTapped: { item in expandedImage = item }
                        )
                    } else {
                        SafariSheetView(url: url)
                    }
                } else if fallbackToSafari {
                    SafariSheetView(url: url)
                } else {
                    ContentUnavailableView {
                        Label("Unable to Extract Article", systemImage: "doc.text.magnifyingglass")
                    } description: {
                        Text("This page may require login or JavaScript rendering.")
                    } actions: {
                        Button("Open in Browser") {
                            openURL(url)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle(cleanHost)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        openURL(url)
                    } label: {
                        Label("Open in Browser", systemImage: "safari")
                    }
                }
            }
            .sheet(item: $nestedLinkURL) { nextURL in
                LinkedArticleReaderSheet(url: nextURL)
            }
            .fullScreenCover(item: $expandedImage) { imageItem in
                ImageLightboxView(item: imageItem)
            }
            .task(id: url) {
                await loadOrFetchLinkedArticle()
            }
        }
    }

    private func loadOrFetchLinkedArticle() async {
        isLoading = true
        defer { isLoading = false }

        // 1. Instant offline load if already pre-archived
        if let cached = try? await container.repository.fetchArchive(storyID: syntheticStoryID) {
            archive = cached
            directory = try? await container.fileStore.storyDirectory(for: syntheticStoryID)
            return
        }

        // 2. Otherwise rip on the fly and cache for offline reading
        var settings = container.downloadSettings
        settings.wifiOnly = false
        settings.respectLowDataMode = false

        if let (archived, status) = try? await container.archiver.archiveURL(
            url,
            storyID: syntheticStoryID,
            fallbackTitle: cleanHost,
            settings: settings
        ), let archived, status.isAvailableOffline {
            try? await container.repository.saveEmbeddedLinkArchive(
                syntheticID: syntheticStoryID,
                url: url,
                archive: archived,
                status: status
            )
            archive = archived
            directory = try? await container.fileStore.storyDirectory(for: syntheticStoryID)
        } else {
            fallbackToSafari = true
        }
    }
}

extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}
