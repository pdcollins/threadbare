import ArticleArchiver
import SwiftSoup
import SwiftUI

public enum ReaderColorTheme: String, CaseIterable, Codable, Sendable, Identifiable {
    case system
    case light
    case sepia
    case dark
    case trueBlackOLED

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .sepia: "Sepia"
        case .dark: "Dark"
        case .trueBlackOLED: "True Black (OLED)"
        }
    }

    public var backgroundHex: String {
        switch self {
        case .system, .light: "#FFFFFF"
        case .sepia: "#F7F0E2"
        case .dark: "#141416"
        case .trueBlackOLED: "#000000"
        }
    }

    public var textHex: String {
        switch self {
        case .system, .light: "#1A1A1D"
        case .sepia: "#362A1E"
        case .dark, .trueBlackOLED: "#EDEDEF"
        }
    }

    public var secondaryTextHex: String {
        switch self {
        case .system, .light: "#636366"
        case .sepia: "#72614E"
        case .dark, .trueBlackOLED: "#98989F"
        }
    }

    public var surfaceHex: String {
        switch self {
        case .system, .light: "#F5F5F7"
        case .sepia: "#EFE5D2"
        case .dark: "#1E1E22"
        case .trueBlackOLED: "#111113"
        }
    }

    public var hairlineHex: String {
        switch self {
        case .system, .light: "rgba(0,0,0,0.10)"
        case .sepia: "rgba(54,42,30,0.14)"
        case .dark, .trueBlackOLED: "rgba(255,255,255,0.12)"
        }
    }

    public var swiftUIBackgroundColor: Color? {
        switch self {
        case .system: nil
        case .light: Color(red: 1, green: 1, blue: 1)
        case .sepia: Color(red: 0.969, green: 0.941, blue: 0.886)
        case .dark: Color(red: 0.078, green: 0.078, blue: 0.086)
        case .trueBlackOLED: .black
        }
    }
}

public enum ReaderFontChoice: String, CaseIterable, Codable, Sendable, Identifiable {
    case systemSans
    case newYorkSerif
    case sfMono
    case atkinsonHyperlegible
    case openDyslexic
    case lexend

    public var id: String { rawValue }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if raw == "dyslexiaFriendly" {
            self = .atkinsonHyperlegible
            return
        }
        self = ReaderFontChoice(rawValue: raw) ?? .newYorkSerif
    }

    public var label: String {
        switch self {
        case .systemSans: "San Francisco"
        case .newYorkSerif: "New York Serif"
        case .sfMono: "SF Mono"
        case .atkinsonHyperlegible: "Atkinson Hyperlegible"
        case .openDyslexic: "OpenDyslexic"
        case .lexend: "Lexend"
        }
    }

    public var cssFontFamily: String {
        switch self {
        case .systemSans: "-apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif"
        case .newYorkSerif: "'New York', ui-serif, Georgia, serif"
        case .sfMono: "ui-monospace, 'SF Mono', Menlo, monospace"
        case .atkinsonHyperlegible: "'TBAtkinsonHyperlegible', 'Atkinson Hyperlegible', -apple-system, sans-serif"
        case .openDyslexic: "'TBOpenDyslexic', 'OpenDyslexic', -apple-system, sans-serif"
        case .lexend: "'TBLexend', 'Lexend', -apple-system, sans-serif"
        }
    }

    public var isAccessibilityFont: Bool {
        switch self {
        case .atkinsonHyperlegible, .openDyslexic, .lexend: true
        case .systemSans, .newYorkSerif, .sfMono: false
        }
    }

    public var previewPostScriptFontName: String? {
        switch self {
        case .atkinsonHyperlegible: "AtkinsonHyperlegible-Regular"
        case .openDyslexic: "OpenDyslexic-Regular"
        case .lexend: "Lexend-Regular"
        case .systemSans, .newYorkSerif, .sfMono: nil
        }
    }
}

public struct ReaderArticleMetadata: Sendable {
    public let title: String
    public let domain: String?
    public let byline: String?
    public let excerpt: String?
    public let readingMinutes: Int?
    public let score: Int?
    public let posterNoteHTML: String?

    public init(
        title: String,
        domain: String? = nil,
        byline: String? = nil,
        excerpt: String? = nil,
        readingMinutes: Int? = nil,
        score: Int? = nil,
        posterNoteHTML: String? = nil
    ) {
        self.title = title
        self.domain = domain
        self.byline = byline
        self.excerpt = excerpt
        self.readingMinutes = readingMinutes
        self.score = score
        self.posterNoteHTML = posterNoteHTML
    }
}

public struct ReaderTypographySettings: Codable, Sendable, Equatable {
    public var theme: ReaderColorTheme = .system
    public var font: ReaderFontChoice = .newYorkSerif
    public var baseFontSizePt: Double = 18
    public var lineHeightMultiplier: Double = 1.62
    public var letterSpacingPt: Double = 0.0

    public init() {}

    public func wrapReaderHTML(title: String, byline: String?, bodyHTML: String) -> String {
        wrapReaderHTML(metadata: ReaderArticleMetadata(title: title, byline: byline), bodyHTML: bodyHTML)
    }

    public func wrapReaderHTML(metadata: ReaderArticleMetadata, bodyHTML: String) -> String {
        let safeTitle = Self.escapeHTML(metadata.title)
        let eyebrowHTML = metadata.domain.map {
            "<div class=\"tb-eyebrow\">\(Self.escapeHTML($0.uppercased()))</div>"
        } ?? ""
        let deckHTML = Self.makeDeckHTML(excerpt: metadata.excerpt, title: metadata.title)
        let metaRowHTML = Self.makeMetaRowHTML(metadata: metadata)
        let posterNoteBlock = Self.makePosterNoteHTML(metadata.posterNoteHTML)
        let optimizedBodyHTML = Self.injectLazyImageAttributes(into: bodyHTML)
        let stylesheet = ReaderStylesheet.css(for: self)

        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=3.0" />
        <style id="tb-theme-style">
        \(stylesheet)
        </style>
        </head>
        <body>
          <header class="tb-masthead">
            \(eyebrowHTML)
            <h1 class="tb-title">\(safeTitle)</h1>
            \(deckHTML)
            \(metaRowHTML)
          </header>
          \(posterNoteBlock)
          <article class="tb-body">
            \(optimizedBodyHTML)
          </article>
        </body>
        </html>
        """
    }

    private static let sentinelPlaceholders: Set<String> = [
        "nil", "null", "none", "n/a", "na", "unknown", "undefined", "by nil", "by null", "by none"
    ]

    private static func makeDeckHTML(excerpt: String?, title: String) -> String {
        guard let excerpt = excerpt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !excerpt.isEmpty,
              !sentinelPlaceholders.contains(excerpt.lowercased()),
              excerpt.lowercased() != title.lowercased() else { return "" }
        return "<p class=\"tb-deck\">\(escapeHTML(excerpt))</p>"
    }

    private static func makeMetaRowHTML(metadata: ReaderArticleMetadata) -> String {
        var parts: [String] = []
        if let byline = metadata.byline?.trimmingCharacters(in: .whitespacesAndNewlines),
           !byline.isEmpty,
           !sentinelPlaceholders.contains(byline.lowercased()) {
            parts.append(escapeHTML(byline))
        }
        if let minutes = metadata.readingMinutes { parts.append("\(minutes) min read") }
        if let score = metadata.score, score > 0 { parts.append("▲ \(score)") }
        return parts.isEmpty ? "" : "<div class=\"tb-meta\">\(parts.joined(separator: " &middot; "))</div>"
    }

    /// Sanitizes untrusted inline HN HTML (`story.textHTML`) locally before injecting into the JS-enabled Reader WebView.
    public static func sanitizeInlineHNHTML(_ html: String) -> String {
        guard let doc = try? SwiftSoup.parseBodyFragment(html) else {
            return "<p>\(escapeHTML(html))</p>"
        }
        try? ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: "")
        return (try? doc.body()?.html()) ?? "<p>\(escapeHTML(html))</p>"
    }

    private static func makePosterNoteHTML(_ noteHTML: String?) -> String {
        guard let noteHTML, !noteHTML.isEmpty else { return "" }
        let sanitized = sanitizeInlineHNHTML(noteHTML)
        guard !sanitized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        return """
        <aside class="tb-poster-note">
          <div class="tb-note-label">POSTER NOTE &amp; LINKS</div>
          \(sanitized)
        </aside>
        """
    }

    /// Adds `loading="lazy" decoding="async"` to inline images beyond the lead image so
    /// photo-heavy articles (e.g. 16+ full-res microscopy photos) never exhaust WebKit's GPU/RAM budget.
    private static func injectLazyImageAttributes(into html: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"<img\b(?![^>]*\bloading=)"#, options: .caseInsensitive) else {
            return html
        }
        let nsHTML = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))
        guard !matches.isEmpty else { return html }
        var output = ""
        output.reserveCapacity(html.count + matches.count * 34)
        var cursor = 0
        for (index, match) in matches.enumerated() {
            let prefixRange = NSRange(location: cursor, length: match.range.location - cursor)
            output += nsHTML.substring(with: prefixRange)
            output += index == 0 ? "<img decoding=\"async\"" : "<img loading=\"lazy\" decoding=\"async\""
            cursor = match.range.location + match.range.length
        }
        output += nsHTML.substring(from: cursor)
        return output
    }

    private static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
