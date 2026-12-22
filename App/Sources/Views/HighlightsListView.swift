import ExportKit
import HNCore
import SwiftUI

struct HighlightsListView: View {
    @Environment(AppContainer.self) private var container
    @State private var highlights: [ReadingHighlight] = []
    @State private var exportedMarkdown = ""

    var body: some View {
        List {
            ForEach(highlights) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.quotedText)
                        .font(.callout)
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
                .padding(.vertical, 4)
            }
            .onDelete { offsets in
                for index in offsets {
                    let id = highlights[index].id
                    Task { try? await container.repository.deleteHighlight(id: id) }
                }
                highlights.remove(atOffsets: offsets)
                Task { await rebuildExportMarkdown() }
            }
        }
        .navigationTitle("Highlights & Notes")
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
                    description: Text("Save passages while reading offline articles to build your personal Markdown clippings library.")
                )
            }
        }
        .task {
            highlights = (try? await container.repository.fetchHighlights()) ?? []
            await rebuildExportMarkdown()
        }
    }

    private func rebuildExportMarkdown() async {
        let grouped = Dictionary(grouping: highlights, by: \.storyID)
        let exporter = MarkdownExporter()
        var sections: [String] = []
        for (storyID, items) in grouped.sorted(by: { $0.key > $1.key }) {
            let story = (try? await container.repository.fetchStory(id: storyID))
                ?? Story(id: storyID, title: "Hacker News Story #\(storyID)", author: "unknown", score: 0, commentCount: 0, createdAt: .now)
            sections.append(exporter.exportNotes(story: story, highlights: items))
        }
        exportedMarkdown = sections.joined(separator: "\n---\n\n")
    }
}
