import Foundation
import HNCore

public struct MarkdownExporter: Sendable {
    public init() {}

    public func exportNotes(story: Story, highlights: [ReadingHighlight]) -> String {
        var lines: [String] = [
            "# \(story.title)",
            "",
            "- **Source:** \(story.url?.absoluteString ?? story.hackerNewsWebURL.absoluteString)",
            "- **HN Thread:** \(story.hackerNewsWebURL.absoluteString)",
            "- **Score:** \(story.score) points | **Comments:** \(story.commentCount)",
            ""
        ]

        if !highlights.isEmpty {
            lines.append("## Highlights")
            lines.append("")
            for item in highlights {
                lines.append("> \(item.quotedText)")
                if let note = item.note, !note.isEmpty {
                    lines.append("")
                    lines.append(note)
                }
                lines.append("")
            }
        }
        return lines.joined(separator: "\n")
    }
}
