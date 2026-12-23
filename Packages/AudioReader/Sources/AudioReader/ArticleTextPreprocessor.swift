import Foundation

/// Cleans technical Hacker News articles and HTML self-posts for natural spoken narration:
/// strips HTML tags/entities, skips raw code blocks, and replaces bare URLs with a brief spoken cue.
public enum ArticleTextPreprocessor {
    public static func paragraphsForSpeech(from rawText: String) -> [String] {
        let normalized = stripHTMLIfNeeded(rawText)
        return normalized
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { paragraph in
                if looksLikeCode(paragraph) {
                    return "Code snippet skipped."
                }
                return paragraph.replacingOccurrences(
                    of: "https?://\\S+",
                    with: "link",
                    options: .regularExpression
                )
            }
    }

    private static func stripHTMLIfNeeded(_ text: String) -> String {
        guard text.contains("<") || text.contains("&") else { return text }
        var result = text
            .replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "(?i)</(p|div|li|h[1-6]|blockquote)>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let entities: [(String, String)] = [
            ("&nbsp;", " "),
            ("&amp;", "&"),
            ("&quot;", "\""),
            ("&#x27;", "'"),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&lt;", "<"),
            ("&gt;", ">")
        ]
        for (entity, replacement) in entities {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        return result
    }

    private static func looksLikeCode(_ line: String) -> Bool {
        let codeTokens = ["func ", "const ", "import ", "class ", "struct ", "=>", "{", "};", "def "]
        let hits = codeTokens.filter { line.contains($0) }.count
        return hits >= 2
    }
}
