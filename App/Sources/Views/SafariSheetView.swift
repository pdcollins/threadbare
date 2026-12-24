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
/// and letting the user bookmark or save the link offline into their library.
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
    @State private var isBookmarked = false
    @State private var isSavedOffline = false
    @State private var saveToast: String?

    private var syntheticStoryID: Int {
        URLSanitizer.stableSyntheticID(for: url)
    }

    private var cleanHost: String {
        url.host?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression) ?? "Post"
    }

    private var isHTTPSURL: Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private func handleNestedLinkTap(_ tapped: URL) {
        let scheme = tapped.scheme?.lowercased()
        let isHTTP = scheme == "http" || scheme == "https"
        if let hnID = URLSanitizer.extractHackerNewsItemID(from: tapped) {
            dismiss()
            container.navigateToStory(id: hnID, openComments: false)
        } else if isHTTP, container.downloadSettings.openLinksInAppReader {
            nestedLinkURL = tapped
        } else {
            openURL(tapped)
        }
    }

    private var themeBackgroundUIColor: UIColor {
        container.typography.theme.swiftUIBackgroundColor.map { UIColor($0) } ?? .systemBackground
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                contentBody
                if let saveToast {
                    Text(saveToast)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
                        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: saveToast)
            .background(container.typography.theme.swiftUIBackgroundColor ?? Color(.systemBackground))
            .navigationTitle(cleanHost)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if archive != nil {
                        Button {
                            Task { await toggleKeepOffline() }
                        } label: {
                            Label(
                                isSavedOffline ? "Saved Offline" : "Save Offline",
                                systemImage: isSavedOffline ? "checkmark.circle.fill" : "arrow.down.circle"
                            )
                            .foregroundStyle(isSavedOffline ? .green : .primary)
                        }
                        Button {
                            Task { await toggleBookmark() }
                        } label: {
                            Label(
                                isBookmarked ? "Remove Bookmark" : "Bookmark",
                                systemImage: isBookmarked ? "bookmark.fill" : "bookmark"
                            )
                            .foregroundStyle(isBookmarked ? .orange : .primary)
                        }
                    }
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

    @ViewBuilder
    private var contentBody: some View {
        if isLoading {
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                Text(cleanHost.uppercased())
                    .font(.caption.bold())
                    .foregroundStyle(.orange)
                Text("Extracting clean reader view & images...")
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
                    content: .readerHTML(html: styled, baseDirectory: dir, bodyKey: "linked-\(syntheticStoryID)"),
                    backgroundColor: themeBackgroundUIColor,
                    themeCSS: ReaderStylesheet.css(for: container.typography),
                    onLinkTapped: { tapped in handleNestedLinkTap(tapped) },
                    onImageTapped: { item in expandedImage = item }
                )
            } else if isHTTPSURL {
                SafariSheetView(url: url)
            } else {
                ContentUnavailableView {
                    Label("Unsupported Link", systemImage: "link")
                } description: {
                    Text("Open this link in its default system app.")
                } actions: {
                    Button("Open Link") { openURL(url) }.buttonStyle(.borderedProminent)
                }
            }
        } else if fallbackToSafari && isHTTPSURL {
            SafariSheetView(url: url)
        } else {
            ContentUnavailableView {
                Label("Unable to Extract Page", systemImage: "doc.text.magnifyingglass")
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

    private func loadOrFetchLinkedArticle() async {
        isLoading = true
        defer { isLoading = false }

        guard isHTTPSURL else { return }

        await refreshSavedFlags()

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
            guard isHTTPSURL else { return }

        await refreshSavedFlags()
        } else {
            fallbackToSafari = true
        }
    }

    private func refreshSavedFlags() async {
        if let existing = try? await container.repository.fetchStory(id: syntheticStoryID) {
            isBookmarked = existing.isBookmarked
        }
        isSavedOffline = (try? await container.repository.fetchSavedExternalFlag(storyID: syntheticStoryID)) ?? false
    }

    private func toggleKeepOffline() async {
        guard archive != nil else { return }
        let next = !isSavedOffline
        try? await container.repository.setSavedExternalFlag(storyID: syntheticStoryID, isSaved: next)
        isSavedOffline = next
        container.notifyLibraryChanged()
        container.scheduleAutoCloudSync()
        showToast(next ? "Saved to Offline tab" : "Removed from Offline tab")
    }

    private func toggleBookmark() async {
        guard archive != nil else { return }
        if let updated = try? await container.repository.toggleBookmark(storyID: syntheticStoryID) {
            isBookmarked = updated
            container.recordBookmarkChange(storyIDs: [syntheticStoryID], isBookmarked: updated)
            if updated && !isSavedOffline {
                try? await container.repository.setSavedExternalFlag(storyID: syntheticStoryID, isSaved: true)
                isSavedOffline = true
            }
            container.notifyLibraryChanged()
            container.scheduleAutoCloudSync()
            showToast(updated ? "Added to Bookmarks" : "Removed from Bookmarks")
        }
    }

    private func showToast(_ message: String) {
        saveToast = message
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.0))
            if saveToast == message {
                saveToast = nil
            }
        }
    }
}

extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}
