import ExportKit
import HNCore
import SwiftUI
import UIKit

struct HighlightsListView: View {
    var onSelectStory: ((Int, String?) -> Void)?
    var onDismiss: (() -> Void)?

    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss
    @State private var highlights: [ReadingHighlight] = []
    @State private var storyTitlesByID: [Int: String] = [:]
    @State private var exportedMarkdown = ""
    @State private var filterText = ""
    @State private var editMode: EditMode = .inactive
    @State private var selectedIDs: Set<UUID> = []
    @State private var hadNonEmptySelection = false
    @State private var showBatchDeleteConfirm = false
    @State private var sharePayload: ShareSheetPayload?

    private var filteredHighlights: [ReadingHighlight] {
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return highlights }
        return highlights.filter { item in
            item.quotedText.localizedCaseInsensitiveContains(query)
                || (item.note?.localizedCaseInsensitiveContains(query) ?? false)
                || (storyTitlesByID[item.storyID]?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    var body: some View {
        List(selection: $selectedIDs) {
            ForEach(filteredHighlights) { item in
                highlightRow(for: item)
                    .tag(item.id)
                    .contextMenu { highlightContextMenu(for: item) }
            }
            .onDelete(perform: deleteHighlights)
        }
        .environment(\.editMode, $editMode)
        .accessibilityIdentifier("qa.highlights.list")
        .navigationTitle(editMode == .active && !selectedIDs.isEmpty ? "\(selectedIDs.count) Selected" : "Highlights & Notes")
        .searchable(text: $filterText, prompt: "Filter highlights")
        .toolbar {
            if editMode == .active {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { finishMultiSelect() }
                        .fontWeight(.semibold)
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Spacer()
                    Button(role: .destructive) {
                        if !selectedIDs.isEmpty { showBatchDeleteConfirm = true }
                    } label: {
                        Label("Delete Selected", systemImage: "trash")
                            .foregroundStyle(selectedIDs.isEmpty ? Color.secondary : Color.red)
                    }
                    .disabled(selectedIDs.isEmpty)
                    Spacer()
                }
            } else {
                if !highlights.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: exportedMarkdown) {
                            Label("Export Markdown", systemImage: "square.and.arrow.up")
                        }
                    }
                }
                if let onDismiss {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: onDismiss)
                    }
                }
            }
        }
        .overlay {
            if highlights.isEmpty {
                ContentUnavailableView(
                    "No Highlights Yet",
                    systemImage: "highlighter",
                    description: Text("Select text while reading or use Highlight in any post to build your clippings library.")
                )
            } else if filteredHighlights.isEmpty {
                ContentUnavailableView.search(text: filterText)
            }
        }
        .alert("Delete Selected Highlights?", isPresented: $showBatchDeleteConfirm) {
            Button("Delete", role: .destructive) {
                deleteHighlights(ids: selectedIDs)
                finishMultiSelect()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let count = selectedIDs.count
            Text("Permanently remove \(count) \(count == 1 ? "highlight" : "highlights") from your library?")
        }
        .sheet(item: $sharePayload) { ActivityShareSheet(items: $0.items).presentationDetents([.medium, .large]) }
        .onChange(of: selectedIDs) { _, newValue in
            if !newValue.isEmpty {
                hadNonEmptySelection = true
            } else if editMode == .active && hadNonEmptySelection {
                finishMultiSelect()
            }
        }
        .onChange(of: editMode) { _, newMode in
            if newMode != .active {
                selectedIDs.removeAll()
                hadNonEmptySelection = false
            }
        }
        .task {
            await loadHighlights()
        }
    }

    @ViewBuilder
    private func highlightRow(for item: ReadingHighlight) -> some View {
        let content = VStack(alignment: .leading, spacing: 6) {
            if let title = storyTitlesByID[item.storyID] {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
            Text("\u{201C}\(item.quotedText)\u{201D}")
                .font(.callout)
                .foregroundStyle(.primary)
                .italic()
            if let note = item.note, !note.isEmpty {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(item.createdAt, style: .date)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .contentShape(Rectangle())

        if editMode == .active {
            content
        } else {
            Button {
                openHighlight(item)
            } label: {
                content
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func highlightContextMenu(for item: ReadingHighlight) -> some View {
        Button {
            openHighlight(item)
        } label: {
            Label("Open Post at Highlight", systemImage: "doc.text")
        }
        Button {
            UIPasteboard.general.string = item.quotedText
        } label: {
            Label("Copy Quote", systemImage: "doc.on.doc")
        }
        if let note = item.note, !note.isEmpty {
            Button {
                UIPasteboard.general.string = "\u{201C}\(item.quotedText)\u{201D}\n\n\(note)"
            } label: {
                Label("Copy Quote & Note", systemImage: "text.quote")
            }
        }
        Button {
            let title = storyTitlesByID[item.storyID] ?? "Threadbare Highlight"
            let notePart = item.note.map { "\n\nNote: \($0)" } ?? ""
            sharePayload = ShareSheetPayload(items: ["\u{201C}\(item.quotedText)\u{201D}\(notePart)\n— \(title)"])
        } label: {
            Label("Share Highlight", systemImage: "square.and.arrow.up")
        }
        Divider()
        Button(role: .destructive) {
            deleteHighlights(ids: [item.id])
        } label: {
            Label("Delete Highlight", systemImage: "trash")
        }
    }

    private func openHighlight(_ item: ReadingHighlight) {
        if let onSelectStory {
            onSelectStory(item.storyID, item.quotedText)
        } else {
            container.navigateToStory(id: item.storyID, openComments: false, targetHighlightQuote: item.quotedText)
            dismiss()
        }
    }

    private func finishMultiSelect() {
        selectedIDs.removeAll()
        hadNonEmptySelection = false
        editMode = .inactive
    }

    private func loadHighlights() async {
        highlights = (try? await container.repository.fetchHighlights()) ?? []
        let storyIDs = Array(Set(highlights.map(\.storyID)))
        let stories = (try? await container.repository.fetchStories(byIDs: storyIDs)) ?? [:]
        storyTitlesByID = stories.mapValues(\.title)
        await rebuildExportMarkdown(storiesByID: stories)
    }

    private func deleteHighlights(at offsets: IndexSet) {
        let idsToDelete = Set(offsets.map { filteredHighlights[$0].id })
        deleteHighlights(ids: idsToDelete)
    }

    private func deleteHighlights(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids {
            Task { try? await container.repository.deleteHighlight(id: id) }
        }
        highlights.removeAll { ids.contains($0.id) }
        container.recordHighlightsDeleted(ids: Array(ids))
        container.notifyLibraryChanged()
        container.scheduleAutoCloudSync()
        Task { await rebuildExportMarkdown(storiesByID: nil) }
    }

    private func rebuildExportMarkdown(storiesByID: [Int: Story]?) async {
        let grouped = Dictionary(grouping: highlights, by: \.storyID)
        let exporter = MarkdownExporter()
        var sections: [String] = []
        for (storyID, items) in grouped.sorted(by: { $0.key > $1.key }) {
            let fetchedStory: Story?
            if let cached = storiesByID?[storyID] {
                fetchedStory = cached
            } else {
                fetchedStory = try? await container.repository.fetchStory(id: storyID)
            }
            let story = fetchedStory
                ?? Story(id: storyID, title: "Hacker News Post #\(storyID)", author: "unknown", score: 0, commentCount: 0, createdAt: .now)
            sections.append(exporter.exportNotes(story: story, highlights: items))
        }
        exportedMarkdown = sections.joined(separator: "\n---\n\n")
    }
}
