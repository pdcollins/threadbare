import AudioReader
import ExportKit
import HNCore
import OfflineStorage
import SwiftUI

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
    @State private var showThemeSheet = false
    @State private var showHighlightSheet = false

    enum ReaderDisplayMode: String, CaseIterable, Identifiable {
        case reader = "Reader"
        case webArchive = "Full Page"
        case pdf = "PDF"
        var id: String { rawValue }
    }

    private var cachedPDFURL: URL? {
        guard let pdfPath = archive?.pdfPath, let dir = storyDirectory else { return nil }
        return dir.appendingPathComponent(pdfPath)
    }

    var body: some View {
        VStack(spacing: 0) {
            if currentStatus == .commentsOnlyPaywalled && story.url != nil {
                HStack(spacing: 8) {
                    Image(systemName: "lock.doc")
                    Text("Site blocked offline fetch or requires login. HN comments are cached offline.")
                        .font(.caption)
                    Spacer()
                }
                .padding(10)
                .background(.orange.opacity(0.15))
            }

            readerBody
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                if archive?.webArchivePath != nil && archive?.readerHTMLPath != nil {
                    Picker("Mode", selection: $viewMode) {
                        Text("Reader").tag(ReaderDisplayMode.reader)
                        Text("Full Page").tag(ReaderDisplayMode.webArchive)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 190)
                }
            }
            ToolbarItemGroup(placement: .secondaryAction) {
                Button {
                    let text = archive?.plainText ?? story.textHTML ?? story.title
                    audioReader.play(storyTitle: story.title, plainText: text)
                } label: {
                    Label("Listen Offline", systemImage: "headphones")
                }

                Button {
                    let text = archive?.plainText ?? story.textHTML ?? story.title
                    audioReader.enqueue(storyTitle: story.title, plainText: text)
                } label: {
                    Label("Add to Audio Queue", systemImage: "text.badge.plus")
                }

                Button {
                    showThemeSheet = true
                } label: {
                    Label("Typography & Theme", systemImage: "textformat.size")
                }

                Button {
                    showHighlightSheet = true
                } label: {
                    Label("Save Highlight / Note", systemImage: "highlighter")
                }

                if let pdfURL = cachedPDFURL {
                    ShareLink(item: pdfURL) {
                        Label("Send PDF to Apple Books", systemImage: "book")
                    }
                } else if let epubURL {
                    ShareLink(item: epubURL) {
                        Label("Send EPUB to Apple Books", systemImage: "book")
                    }
                } else {
                    Button {
                        Task { await prepareEPUB() }
                    } label: {
                        Label("Export to Apple Books (EPUB)", systemImage: "book")
                    }
                }

                ShareLink(item: markdownExportText) {
                    Label("Export as Markdown", systemImage: "doc.plaintext")
                }

                if let articleURL = story.url {
                    Button {
                        openURL(articleURL)
                    } label: {
                        Label("Open Original Article in Safari", systemImage: "safari")
                    }
                }

                Button {
                    openURL(story.hackerNewsWebURL)
                } label: {
                    Label("Open on HN to Vote / Reply", systemImage: "arrow.up.right.square")
                }
            }
        }
        .sheet(isPresented: $showThemeSheet) {
            ReaderThemeSheet()
        }
        .sheet(isPresented: $showHighlightSheet) {
            HighlightComposerSheet(storyID: story.id) {
                await refreshMarkdownExport()
            }
        }
        .task(id: story.id) {
            currentStatus = story.offlineStatus
            epubURL = nil
            archive = try? await container.repository.fetchArchive(storyID: story.id)
            storyDirectory = try? await container.fileStore.storyDirectory(for: story.id)
            selectDefaultViewMode()
            await refreshMarkdownExport()
            try? await container.repository.markRead(storyID: story.id)
        }
    }

    private func selectDefaultViewMode() {
        if archive?.pdfPath != nil {
            viewMode = .pdf
        } else if archive?.readerHTMLPath != nil {
            viewMode = .reader
        } else if archive?.webArchivePath != nil {
            viewMode = .webArchive
        }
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
                        content: .webArchive(
                            fileURL: dir.appendingPathComponent(waPath),
                            originalURL: archive.sourceURL
                        )
                    )
                }
            case .reader:
                if let htmlPath = archive.readerHTMLPath,
                   let rawHTML = try? String(contentsOf: dir.appendingPathComponent(htmlPath), encoding: .utf8) {
                    let styled = container.typography.wrapReaderHTML(
                        title: archive.extractedTitle,
                        byline: archive.byline,
                        bodyHTML: rawHTML
                    )
                    OfflineHTMLWebView(content: .readerHTML(html: styled, baseDirectory: dir))
                }
            }
        } else if let selfText = story.textHTML, !selfText.isEmpty {
            let styled = container.typography.wrapReaderHTML(
                title: story.title,
                byline: "by \(story.author) — \(story.score) points",
                bodyHTML: selfText
            )
            OfflineHTMLWebView(
                content: .readerHTML(
                    html: styled,
                    baseDirectory: storyDirectory ?? FileManager.default.temporaryDirectory
                )
            )
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(story.title)
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    if let domain = story.domain {
                        Text(domain).font(.subheadline).foregroundStyle(.secondary)
                    }
                    ContentUnavailableView {
                        Label("Not Archived Offline Yet", systemImage: "arrow.down.circle")
                    } description: {
                        Text("Download this story to read it offline with images, audio narration, and Apple Books EPUB export.")
                    } actions: {
                        Button {
                            Task { await downloadNow() }
                        } label: {
                            if isDownloading {
                                ProgressView()
                            } else {
                                Text("Download Now")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isDownloading)
                    }
                }
                .padding()
            }
        }
    }

    private func downloadNow() async {
        isDownloading = true
        defer { isDownloading = false }
        if let status = try? await container.syncCoordinator.archiveSingleStory(
            story,
            settings: container.downloadSettings
        ) {
            currentStatus = status
        }
        archive = try? await container.repository.fetchArchive(storyID: story.id)
        storyDirectory = try? await container.fileStore.storyDirectory(for: story.id)
        selectDefaultViewMode()
        container.notifyLibraryChanged()
    }

    private func prepareEPUB() async {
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

    private func refreshMarkdownExport() async {
        let storyHighlights = (try? await container.repository.fetchHighlights(storyID: story.id)) ?? []
        markdownExportText = MarkdownExporter().exportNotes(story: story, highlights: storyHighlights)
    }
}

private struct HighlightComposerSheet: View {
    let storyID: Int
    let onSaved: () async -> Void

    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss
    @State private var quote = ""
    @State private var note = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Quoted Passage") {
                    TextEditor(text: $quote).frame(minHeight: 80)
                }
                Section("Personal Note (Optional)") {
                    TextField("Add note...", text: $note)
                }
            }
            .navigationTitle("Save Highlight")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            let highlight = ReadingHighlight(
                                storyID: storyID,
                                quotedText: quote,
                                note: note.isEmpty ? nil : note
                            )
                            try? await container.repository.saveHighlight(highlight)
                            await onSaved()
                            dismiss()
                        }
                    }
                    .disabled(quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

private struct ReaderThemeSheet: View {
    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var bindable = container
        NavigationStack {
            Form {
                Picker("Theme", selection: $bindable.typography.theme) {
                    ForEach(ReaderColorTheme.allCases) { themeChoice in
                        Text(themeChoice.label).tag(themeChoice)
                    }
                }
                Picker("Font", selection: $bindable.typography.font) {
                    ForEach(ReaderFontChoice.allCases) { fontChoice in
                        Text(fontChoice.label).tag(fontChoice)
                    }
                }
                Stepper(
                    "Size: \(Int(bindable.typography.baseFontSizePt)) pt",
                    value: $bindable.typography.baseFontSizePt,
                    in: 13...30,
                    step: 1
                )
                Stepper(
                    "Line Height: \(String(format: "%.2f", bindable.typography.lineHeightMultiplier))×",
                    value: $bindable.typography.lineHeightMultiplier,
                    in: 1.2...2.2,
                    step: 0.1
                )
                Stepper(
                    "Letter Spacing: \(String(format: "%.1f", bindable.typography.letterSpacingPt)) pt",
                    value: $bindable.typography.letterSpacingPt,
                    in: 0.0...2.0,
                    step: 0.2
                )
            }
            .navigationTitle("Reader Typography")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}
