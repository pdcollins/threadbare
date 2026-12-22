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
    @State private var viewMode: ReaderDisplayMode = .reader
    @State private var epubURL: URL?
    @State private var showThemeSheet = false
    @State private var showHighlightSheet = false
    @State private var highlightQuote = ""
    @State private var highlightNote = ""

    enum ReaderDisplayMode: String, CaseIterable, Identifiable {
        case reader = "Reader"
        case webArchive = "Full Page"
        case pdf = "PDF"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            if story.offlineStatus == .commentsOnlyPaywalled {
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
                    showThemeSheet = true
                } label: {
                    Label("Typography & Theme", systemImage: "textformat.size")
                }

                Button {
                    showHighlightSheet = true
                } label: {
                    Label("Save Highlight / Note", systemImage: "highlighter")
                }

                if let epubURL {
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

                Button {
                    openURL(story.hackerNewsWebURL)
                } label: {
                    Label("Open in Safari to Vote / Reply", systemImage: "safari")
                }
            }
        }
        .sheet(isPresented: $showThemeSheet) {
            ReaderThemeSheet()
        }
        .sheet(isPresented: $showHighlightSheet) {
            NavigationStack {
                Form {
                    Section("Quoted Passage") {
                        TextEditor(text: $highlightQuote).frame(minHeight: 80)
                    }
                    Section("Personal Note (Optional)") {
                        TextField("Add note...", text: $highlightNote)
                    }
                }
                .navigationTitle("Save Highlight")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showHighlightSheet = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            Task {
                                let hl = ReadingHighlight(
                                    storyID: story.id,
                                    quotedText: highlightQuote,
                                    note: highlightNote.isEmpty ? nil : highlightNote
                                )
                                try? await container.repository.saveHighlight(hl)
                                highlightQuote = ""
                                highlightNote = ""
                                showHighlightSheet = false
                            }
                        }
                        .disabled(highlightQuote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .task(id: story.id) {
            archive = try? await container.repository.fetchArchive(storyID: story.id)
            storyDirectory = try? await container.fileStore.storyDirectory(for: story.id)
            if archive?.pdfPath != nil {
                viewMode = .pdf
            } else if archive?.readerHTMLPath != nil {
                viewMode = .reader
            } else if archive?.webArchivePath != nil {
                viewMode = .webArchive
            }
            try? await container.repository.markRead(storyID: story.id)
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
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(story.title)
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    if let domain = story.domain {
                        Text(domain).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let selfText = story.textHTML {
                        Text(selfText).font(.body).lineSpacing(6)
                    } else {
                        ContentUnavailableView {
                            Label("Not Archived Offline Yet", systemImage: "arrow.down.circle")
                        } description: {
                            Text("Download this story to read it offline with images, audio narration, and Apple Books EPUB export.")
                        } actions: {
                            Button("Download Now") {
                                Task {
                                    _ = try? await container.syncCoordinator.archiveSingleStory(
                                        story,
                                        settings: container.downloadSettings
                                    )
                                    archive = try? await container.repository.fetchArchive(storyID: story.id)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
                .padding()
            }
        }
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
            outputDirectory: FileManager.default.temporaryDirectory
        )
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
                    ForEach(ReaderColorTheme.allCases) { t in
                        Text(t.label).tag(t)
                    }
                }
                Picker("Font", selection: $bindable.typography.font) {
                    ForEach(ReaderFontChoice.allCases) { f in
                        Text(f.label).tag(f)
                    }
                }
                Stepper("Size: \(Int(bindable.typography.baseFontSizePt)) pt", value: $bindable.typography.baseFontSizePt, in: 13...30, step: 1)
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
