import ExportKit
import HNCore
import SwiftUI

struct HighlightsListView: View {
    @Environment(AppContainer.self) private var container
    @State private var highlights: [ReadingHighlight] = []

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
            }
        }
        .navigationTitle("Highlights & Notes")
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
        }
    }
}
