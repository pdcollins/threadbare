import Foundation
import HNCore

public struct MarkdownExporter: Sendable {
    public init() {}

    public func exportNotes(story: Story, highlights: [ReadingHighlight]) -> String {
        let singleLineTitle = story.title
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var lines: [String] = [
            "# \(singleLineTitle.isEmpty ? "Hacker News Post #\(story.id)" : singleLineTitle)",
            "",
            "- **Source:** \(story.url?.absoluteString ?? story.hackerNewsWebURL.absoluteString)"
        ]
        if !story.isExternalLinkPost {
            lines.append("- **HN Thread:** \(story.hackerNewsWebURL.absoluteString)")
            lines.append("- **Score:** \(story.score) points | **Comments:** \(story.commentCount)")
        }
        lines.append("")

        if !highlights.isEmpty {
            lines.append("## Highlights")
            lines.append("")
            for item in highlights {
                let quoteLines = item.quotedText.components(separatedBy: .newlines)
                for quoteLine in quoteLines {
                    lines.append(quoteLine.isEmpty ? ">" : "> \(quoteLine)")
                }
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
