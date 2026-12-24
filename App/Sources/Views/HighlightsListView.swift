import ExportKit
import HNCore
import SwiftUI

struct HighlightsListView: View {
    var onSelectStory: ((Int) -> Void)?

    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss
    @State private var highlights: [ReadingHighlight] = []
    @State private var storyTitlesByID: [Int: String] = [:]
    @State private var exportedMarkdown = ""
    @State private var filterText = ""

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
        List {
            ForEach(filteredHighlights) { item in
                Button {
                    if let onSelectStory {
                        onSelectStory(item.storyID)
                    } else {
                        container.navigateToStory(id: item.storyID, openComments: false)
                        dismiss()
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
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
                }
                .buttonStyle(.plain)
            }
            .onDelete(perform: deleteHighlights)
        }
        .navigationTitle("Highlights & Notes")
        .searchable(text: $filterText, prompt: "Filter highlights")
        .toolbar {
            if !highlights.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: exportedMarkdown) {
                        Label("Export Markdown", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .overlay {
            if highlights.isEmpty {
                ContentUnavailableView(
                    "No Highlights Yet",
                    systemImage: "highlighter",
                    description: Text("Select text while reading or use Highlight in any article to build your clippings library.")
                )
            } else if filteredHighlights.isEmpty {
                ContentUnavailableView.search(text: filterText)
            }
        }
        .task {
            await loadHighlights()
        }
    }

    private func loadHighlights() async {
        highlights = (try? await container.repository.fetchHighlights()) ?? []
        let storyIDs = Array(Set(highlights.map(\.storyID)))
        let stories = (try? await container.repository.fetchStories(byIDs: storyIDs)) ?? [:]
        storyTitlesByID = stories.mapValues(\.title)
        await rebuildExportMarkdown(storiesByID: stories)
    }

    private func deleteHighlights(at offsets: IndexSet) {
        let toDelete = offsets.map { filteredHighlights[$0] }
        let idsToDelete = Set(toDelete.map(\.id))
        for item in toDelete {
            Task { try? await container.repository.deleteHighlight(id: item.id) }
        }
        highlights.removeAll { idsToDelete.contains($0.id) }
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
                ?? Story(id: storyID, title: "Hacker News Story #\(storyID)", author: "unknown", score: 0, commentCount: 0, createdAt: .now)
            sections.append(exporter.exportNotes(story: story, highlights: items))
        }
        exportedMarkdown = sections.joined(separator: "\n---\n\n")
    }
}
