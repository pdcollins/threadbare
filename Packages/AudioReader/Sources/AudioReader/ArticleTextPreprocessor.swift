import Foundation

/// Cleans technical Hacker News articles for natural spoken narration:
/// skips raw code blocks and replaces bare URLs with a brief spoken cue.
public enum ArticleTextPreprocessor {
    public static func paragraphsForSpeech(from plainText: String) -> [String] {
        plainText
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

    private static func looksLikeCode(_ line: String) -> Bool {
        let codeTokens = ["func ", "const ", "import ", "class ", "struct ", "=>", "{", "};", "def "]
        let hits = codeTokens.filter { line.contains($0) }.count
        return hits >= 2
    }
}
