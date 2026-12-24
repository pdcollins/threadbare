import UIKit

enum CommentHTMLParser {
    private static let inlineTokenRegex = try? NSRegularExpression(
        pattern: "(?is)<a\\s+[^>]*href=[\"']([^\"']+)[\"'][^>]*>(.*?)</a>|<code>(.*?)</code>|<(?:i|em)>(.*?)</(?:i|em)>|<(?:b|strong)>(.*?)</(?:b|strong)>"
    )
    private static let preBlockRegex = try? NSRegularExpression(
        pattern: "(?is)<pre>\\s*(?:<code>)?(.*?)(?:</code>)?\\s*</pre>"
    )

    static func nsAttributedString(
        from html: String,
        isDeleted: Bool,
        searchQuery: String = ""
    ) -> NSAttributedString {
        let baseFont = UIFont.preferredFont(forTextStyle: .subheadline)
        let fonts = InlineFonts(
            base: baseFont,
            italic: fontWithTrait(.traitItalic, from: baseFont),
            bold: fontWithTrait(.traitBold, from: baseFont),
            mono: UIFont.monospacedSystemFont(ofSize: max(12, baseFont.pointSize - 1), weight: .regular)
        )
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 3.5

        var codeBlocks: [String] = []
        let withPlaceholders = extractPreBlocks(from: html, into: &codeBlocks)
        let normalized = withPlaceholders
            .replacingOccurrences(of: "(?i)<p>", with: "\n\n", options: .regularExpression)
            .replacingOccurrences(of: "(?i)</p>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)

        let result = NSMutableAttributedString()
        let rawParagraphs = normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for (index, rawPara) in rawParagraphs.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(string: "\n\n", attributes: [.font: baseFont, .paragraphStyle: paragraphStyle]))
            }
            result.append(renderParagraph(
                rawPara,
                codeBlocks: codeBlocks,
                isDeleted: isDeleted,
                paragraphStyle: paragraphStyle,
                fonts: fonts
            ))
        }

        applySearchHighlight(searchQuery, to: result)
        return result
    }

    private static func renderParagraph(
        _ rawPara: String,
        codeBlocks: [String],
        isDeleted: Bool,
        paragraphStyle: NSParagraphStyle,
        fonts: InlineFonts
    ) -> NSAttributedString {
        if let codeIdx = codeBlockIndex(from: rawPara), codeBlocks.indices.contains(codeIdx) {
            let codeStyle = NSMutableParagraphStyle()
            codeStyle.lineSpacing = 2.0
            codeStyle.headIndent = 10
            codeStyle.firstLineHeadIndent = 10
            return NSAttributedString(string: codeBlocks[codeIdx], attributes: [
                .font: fonts.mono,
                .foregroundColor: isDeleted ? UIColor.secondaryLabel : UIColor.label,
                .backgroundColor: UIColor.secondarySystemFill,
                .paragraphStyle: codeStyle
            ])
        }
        let plainCheck = decodeEntities(stripTags(rawPara)).trimmingCharacters(in: .whitespaces)
        let isQuote = plainCheck.hasPrefix(">")
        let attrs: [NSAttributedString.Key: Any] = [
            .font: isQuote ? fonts.italic : fonts.base,
            .foregroundColor: (isQuote || isDeleted) ? UIColor.secondaryLabel : UIColor.label,
            .paragraphStyle: paragraphStyle
        ]
        return parseInline(rawPara, baseAttributes: attrs, fonts: fonts)
    }

    static func plainText(from html: String) -> String {
        let normalized = html
            .replacingOccurrences(of: "(?i)<p>", with: "\n\n", options: .regularExpression)
            .replacingOccurrences(of: "(?i)</p>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
        return decodeEntities(stripTags(normalized)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct InlineFonts {
        let base: UIFont
        let italic: UIFont
        let bold: UIFont
        let mono: UIFont
    }

    private static func extractPreBlocks(from html: String, into blocks: inout [String]) -> String {
        guard let regex = preBlockRegex else { return html }
        let nsText = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return html }
        var output = ""
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                output += nsText.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            let codeRaw = nsText.substring(with: match.range(at: 1))
            let cleaned = decodeEntities(stripTags(codeRaw)).trimmingCharacters(in: .newlines)
            let idx = blocks.count
            blocks.append(cleaned)
            output += "\n\n__TB_CODE_BLOCK_\(idx)__\n\n"
            cursor = match.range.location + match.range.length
        }
        if cursor < nsText.length {
            output += nsText.substring(from: cursor)
        }
        return output
    }

    private static func codeBlockIndex(from paragraph: String) -> Int? {
        guard paragraph.hasPrefix("__TB_CODE_BLOCK_"), paragraph.hasSuffix("__") else { return nil }
        let inner = paragraph.dropFirst("__TB_CODE_BLOCK_".count).dropLast(2)
        return Int(inner)
    }

    private static func parseInline(
        _ fragment: String,
        baseAttributes: [NSAttributedString.Key: Any],
        fonts: InlineFonts
    ) -> NSAttributedString {
        guard let regex = inlineTokenRegex else {
            return NSAttributedString(string: decodeEntities(stripTags(fragment)), attributes: baseAttributes)
        }
        let output = NSMutableAttributedString()
        let nsText = fragment as NSString
        var cursor = 0
        for match in regex.matches(in: fragment, range: NSRange(location: 0, length: nsText.length)) {
            if match.range.location > cursor {
                let before = nsText.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                output.append(NSAttributedString(string: decodeEntities(stripTags(before)), attributes: baseAttributes))
            }
            if match.range(at: 1).location != NSNotFound {
                let href = decodeEntities(nsText.substring(with: match.range(at: 1)))
                let label = decodeEntities(stripTags(nsText.substring(with: match.range(at: 2))))
                var linkAttrs = baseAttributes
                if let url = URL(string: href),
                   let scheme = url.scheme?.lowercased(),
                   ["http", "https", "mailto", "tel"].contains(scheme) {
                    linkAttrs[.link] = url
                    linkAttrs[.foregroundColor] = UIColor.systemOrange
                    linkAttrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
                output.append(NSAttributedString(string: label.isEmpty ? href : label, attributes: linkAttrs))
            } else if match.range(at: 3).location != NSNotFound {
                let code = decodeEntities(stripTags(nsText.substring(with: match.range(at: 3))))
                var codeAttrs = baseAttributes
                codeAttrs[.font] = fonts.mono
                codeAttrs[.backgroundColor] = UIColor.secondarySystemFill
                output.append(NSAttributedString(string: code, attributes: codeAttrs))
            } else if match.range(at: 4).location != NSNotFound {
                let italic = decodeEntities(stripTags(nsText.substring(with: match.range(at: 4))))
                var italicAttrs = baseAttributes
                italicAttrs[.font] = fonts.italic
                output.append(NSAttributedString(string: italic, attributes: italicAttrs))
            } else if match.range(at: 5).location != NSNotFound {
                let bold = decodeEntities(stripTags(nsText.substring(with: match.range(at: 5))))
                var boldAttrs = baseAttributes
                boldAttrs[.font] = fonts.bold
                output.append(NSAttributedString(string: bold, attributes: boldAttrs))
            }
            cursor = match.range.location + match.range.length
        }
        if cursor < nsText.length {
            let tail = nsText.substring(from: cursor)
            output.append(NSAttributedString(string: decodeEntities(stripTags(tail)), attributes: baseAttributes))
        }
        return output
    }

    private static func applySearchHighlight(_ query: String, to attributed: NSMutableAttributedString) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let fullText = attributed.string as NSString
        var searchRange = NSRange(location: 0, length: fullText.length)
        let highlightColor = UIColor.systemOrange.withAlphaComponent(0.28)
        while searchRange.location < fullText.length {
            let found = fullText.range(of: trimmed, options: .caseInsensitive, range: searchRange)
            if found.location == NSNotFound { break }
            attributed.addAttribute(.backgroundColor, value: highlightColor, range: found)
            let nextStart = found.location + found.length
            searchRange = NSRange(location: nextStart, length: fullText.length - nextStart)
        }
    }

    private static func fontWithTrait(_ trait: UIFontDescriptor.SymbolicTraits, from base: UIFont) -> UIFont {
        if let desc = base.fontDescriptor.withSymbolicTraits(trait) {
            return UIFont(descriptor: desc, size: base.pointSize)
        }
        return base
    }

    private static func stripTags(_ raw: String) -> String {
        raw.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    }

    private static func decodeEntities(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x2F;", with: "/")
            .replacingOccurrences(of: "&#x2f;", with: "/")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}
