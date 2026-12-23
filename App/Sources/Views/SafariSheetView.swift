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

/// Rips any tapped external link on the fly into Threadbare's Apple News-style editorial Reader,
/// including local images, with a 1-tap Safari fallback for paywalled or interactive pages.
struct LinkedArticleReaderSheet: View {
    let url: URL

    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss

    @State private var archive: ArchivedArticle?
    @State private var directory: URL?
    @State private var isLoading = true
    @State private var fallbackToSafari = false
    @State private var nestedLinkURL: URL?

    private var syntheticStoryID: Int {
        Int(abs(url.absoluteString.hashValue % 800_000_000)) + 150_000_000
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    VStack(spacing: 14) {
                        ProgressView()
                            .controlSize(.large)
                        Text(url.host?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression).uppercased() ?? "LOADING")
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
                                domain: url.host?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression),
                                byline: archive.byline,
                                excerpt: archive.excerpt,
                                readingMinutes: archive.estimatedReadingMinutes
                            ),
                            bodyHTML: rawHTML
                        )
                        OfflineHTMLWebView(
                            content: .readerHTML(html: styled, baseDirectory: dir),
                            onLinkTapped: { tapped in nestedLinkURL = tapped }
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
                        Button("Open in In-App Safari") {
                            fallbackToSafari = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle(url.host?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression) ?? "Article")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        fallbackToSafari = true
                    } label: {
                        Label("Open in Safari", systemImage: "safari")
                    }
                }
            }
            .sheet(item: $nestedLinkURL) { nextURL in
                LinkedArticleReaderSheet(url: nextURL)
            }
            .task(id: url) {
                await fetchLinkedArticle()
            }
        }
    }

    private func fetchLinkedArticle() async {
        isLoading = true
        defer { isLoading = false }

        var settings = container.downloadSettings
        settings.wifiOnly = false
        settings.respectLowDataMode = false

        if let (archived, status) = try? await container.archiver.archiveURL(
            url,
            storyID: syntheticStoryID,
            fallbackTitle: url.host ?? "Linked Article",
            settings: settings
        ), let archived, status.isAvailableOffline {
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
