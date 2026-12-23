import Foundation

/// Cleans technical Hacker News articles and HTML self-posts for natural spoken narration:
/// strips HTML tags/entities, splits long single-line text into natural sentence chunks,
/// skips raw code blocks, and replaces bare URLs with a brief spoken cue.
public enum ArticleTextPreprocessor {
    private static let maxChunkLength = 280

    public static func paragraphsForSpeech(from rawText: String) -> [String] {
        let normalized = stripHTMLIfNeeded(rawText)
        let rawParagraphs = normalized
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var chunks: [String] = []
        for paragraph in rawParagraphs {
            if looksLikeCode(paragraph) {
                chunks.append("Code snippet skipped.")
                continue
            }
            let cleaned = paragraph.replacingOccurrences(
                of: "https?://\\S+",
                with: "link",
                options: .regularExpression
            )
            if cleaned.count <= maxChunkLength {
                chunks.append(cleaned)
            } else {
                chunks.append(contentsOf: splitIntoSentenceChunks(cleaned, maxLength: maxChunkLength))
            }
        }
        return chunks
    }

    private static func splitIntoSentenceChunks(_ text: String, maxLength: Int) -> [String] {
        var sentences: [String] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .bySentences) { substring, _, _, _ in
            if let trimmed = substring?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                sentences.append(trimmed)
            }
        }
        guard !sentences.isEmpty else { return [text] }

        var result: [String] = []
        var buffer = ""
        for sentence in sentences {
            if buffer.isEmpty {
                buffer = sentence
            } else if buffer.count + 1 + sentence.count <= maxLength {
                buffer += " " + sentence
            } else {
                result.append(buffer)
                buffer = sentence
            }
        }
        if !buffer.isEmpty {
            result.append(buffer)
        }
        return result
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
