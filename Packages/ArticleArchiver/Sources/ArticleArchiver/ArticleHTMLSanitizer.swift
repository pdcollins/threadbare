import Foundation
import ImageIO
import SwiftSoup

/// Post-Readability semantic HTML sanitizer designed to produce Apple News-caliber Reader views:
/// - Strips interactive chrome (`<button>`, `<nav>`, `<svg>` UI icons, author avatars, forms, modals, TOC chips)
/// - Strips inline `style`, `class`, `width`, `height`, and event handlers so site CSS can never cause overlapping text
/// - Formats raw ISO-8601 live-blog timestamps (e.g. `2026-12-22T19:40:09.193Z`) into human-readable dates
/// - Deduplicates leading title/byline blocks that repeat the Reader masthead
/// - Validates downloaded images via `ImageIO` to reject corrupt files, 1×1 pixels, and tiny UI icons
public enum ArticleHTMLSanitizer {
    private static let chromeSelectors: [String] = [
        "script", "style", "noscript", "template", "iframe", "object", "embed",
        "nav", "footer", "aside", "form", "button", "input", "select", "textarea", "label", "dialog", "menu",
        "svg", "canvas",
        "[hidden]", "[aria-hidden=true]",
        "[role=navigation]", "[role=banner]", "[role=complementary]", "[role=button]", "[role=menu]", "[role=dialog]",
        "[id*=toc]", "[id*=table-of-contents]", "[id*=comments]", "[id*=sidebar]"
    ]

    private static let chromeClassTokenKeywords: [String] = [
        "toc", "table-of-contents", "share-", "social-share", "social-links", "social-bar", "social-buttons",
        "newsletter-signup", "newsletter-form", "newsletter-box", "newsletter-cta", "newsletter-widget",
        "subscribe-widget", "subscription-widget", "related", "breadcrumb", "cookie", "modal", "popup",
        "sidebar", "toolbar", "sr-only", "visually-hidden", "author-avatar", "author-image", "headshot"
    ]

    private static let allowedAttributesByTag: [String: Set<String>] = [
        "a": ["href", "title"],
        "img": ["src", "alt", "title"],
        "video": ["controls", "playsinline", "preload", "poster", "src"],
        "source": ["src", "type"],
        "th": ["colspan", "rowspan"],
        "td": ["colspan", "rowspan"],
        "ol": ["start"],
        "code": ["class"]
    ]

    private static let ignoredImageKeywords = [
        "logo", "icon", "avatar", "badge", "emoji", "spinner", "loader",
        "pixel", "spacer", "1x1", "favicon", "headshot", "profile-pic", "author-photo"
    ]

    /// Pre-cleans raw HTML before Readability or cleans Readability output into pure semantic article HTML.
    public static func cleanDocument(_ doc: Document, articleTitle: String) throws {
        for selector in chromeSelectors {
            _ = try? doc.select(selector).remove()
        }
        _ = try? doc.select("[class*=avatar] img, [class*=byline] img").remove()
        removeChromeByClassTokens(in: doc, keywords: chromeClassTokenKeywords)
        try stripAllNoiseAttributes(in: doc)
        try formatRawISOTimestamps(in: doc)
        try normalizeEditorialTimestamps(in: doc)
        try stripMediaPlayerAndAdNoise(in: doc)
        try stripLeadingNavAndBreadcrumbNoise(in: doc, articleTitle: articleTitle)
        try stripTrailingJunkSections(in: doc)
        try structureCardsAndSocialPosts(in: doc)
        try wrapTablesForScrolling(in: doc)
        try removeDuplicateTitleHeading(in: doc, articleTitle: articleTitle)
        try removeEmptyContainers(in: doc)
    }

    /// Removes elements matching chrome class tokens while ignoring Tailwind arbitrary values / CSS variables
    /// (such as Mintlify's `lg:ml-[...var(--sidebar-width)...]` on the main content wrapper!) and never deleting
    /// elements that wrap `<main>`, `<article>`, `#content`, or `.mdx-content`.
    public static func removeChromeByClassTokens(in doc: Document, keywords: [String]) {
        guard let body = doc.body() else { return }
        let totalBodyText = max(1, ((try? body.text()) ?? "").count)
        let elements = (try? body.select("[class]").array()) ?? []

        for element in elements where element.parent() != nil {
            let rawClass = (try? element.className()) ?? ""
            guard !rawClass.isEmpty else { continue }
            let tokens = rawClass.split(whereSeparator: \.isWhitespace).map { String($0).lowercased() }
            let matched = tokens.contains { token in
                // Skip Tailwind arbitrary expressions & variant modifiers (e.g. `lg:ml-[...var(--sidebar-width)...]`)
                if token.contains("[") || token.contains("]") || token.contains("(") || token.contains(":") {
                    return false
                }
                return keywords.contains { keyword in
                    token == keyword || token.hasPrefix("\(keyword)-") || token.hasSuffix("-\(keyword)")
                        || token.contains(keyword)
                }
            }
            guard matched else { continue }

            // Never delete a layout container holding the primary article/docs content
            let wrapsPrimary = ((try? element.select("main, article, #content, .mdx-content, [itemprop=articleBody]").isEmpty()) == false)
            if wrapsPrimary { continue }

            let ownTextLen = ((try? element.text()) ?? "").count
            if totalBodyText > 600 && Double(ownTextLen) / Double(totalBodyText) > 0.45 {
                continue
            }
            try? element.remove()
        }
    }

    /// Validates that downloaded bytes decode as a real raster image large enough to be article media
    /// (not a corrupt WebP, HTML error response, tracking pixel, or tiny UI icon).
    public static func isValidArticleImage(data: Data, url: URL) -> Bool {
        guard data.count >= 1_024, data.count <= 18_000_000 else { return false }

        let fullPath = url.path.lowercased()
        if ignoredImageKeywords.contains(where: { fullPath.contains($0) }) {
            return false
        }

        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else {
            return false
        }

        guard width >= 160, height >= 90 else { return false }
        return true
    }

    /// Converts raw ISO-8601 strings (like `2026-12-22T19:40:09.193Z` common on live blogs)
    /// into clean editorial timestamps (`Dec 22, 2026 · 2:40 PM`).
    public static func formatRawISOTimestamps(in doc: Document) throws {
        guard let body = doc.body() else { return }
        let isoRegex = try NSRegularExpression(
            pattern: #"^\s*(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2}))\s*$"#
        )
        let isoWithFractional = ISO8601DateFormatter()
        isoWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoBasic = ISO8601DateFormatter()
        isoBasic.formatOptions = [.withInternetDateTime]

        let displayFormatter = DateFormatter()
        displayFormatter.dateFormat = "MMM d, yyyy · h:mm a"

        let candidates = try body.select("time, p, span, div")
        for element in candidates.array() where element.children().isEmpty() {
            let text = ((try? element.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 19, text.count <= 32 else { continue }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            guard isoRegex.firstMatch(in: text, range: range) != nil else { continue }
            if let date = isoWithFractional.date(from: text) ?? isoBasic.date(from: text) {
                _ = try? element.text(displayFormatter.string(from: date))
            }
        }
    }

    private static func stripAllNoiseAttributes(in doc: Document) throws {
        guard let body = doc.body() else { return }
        let preserved = Set(ArticleHTMLPreprocessor.preservedClasses)
        let allElements = try body.getAllElements()
        for element in allElements.array() {
            let tag = element.tagName().lowercased()
            let allowed = allowedAttributesByTag[tag] ?? []
            guard let attrs = element.getAttributes() else { continue }
            for attr in attrs.asList() {
                let key = attr.getKey().lowercased()
                if key == "class" {
                    let kept = attr.getValue()
                        .split(whereSeparator: \.isWhitespace)
                        .map(String.init)
                        .filter { preserved.contains($0) || (tag == "code" && $0.hasPrefix("language-")) }
                    if kept.isEmpty {
                        try element.removeAttr(attr.getKey())
                    } else {
                        try element.attr("class", kept.joined(separator: " "))
                    }
                    continue
                }
                if !allowed.contains(key) {
                    try element.removeAttr(attr.getKey())
                }
            }
        }
    }

    private static func removeDuplicateTitleHeading(in doc: Document, articleTitle: String) throws {
        guard let body = doc.body() else { return }
        let normalizedTitle = normalizeForComparison(articleTitle)
        let titleTokens = significantWords(from: normalizedTitle)
        guard !normalizedTitle.isEmpty else { return }

        let headings = try body.select("h1, h2").array().prefix(2)
        for heading in headings {
            let text = normalizeForComparison((try? heading.text()) ?? "")
            guard !text.isEmpty else { continue }
            let headingTokens = significantWords(from: text)
            let overlapCount = headingTokens.intersection(titleTokens).count
            let highWordOverlap = !headingTokens.isEmpty && Double(overlapCount) / Double(headingTokens.count) >= 0.6

            if text == normalizedTitle || normalizedTitle.contains(text) || text.contains(normalizedTitle) || highWordOverlap {
                try heading.remove()
                break
            }
        }
    }

    private static func significantWords(from normalized: String) -> Set<String> {
        Set(normalized.split(separator: " ").map(String.init).filter { $0.count >= 3 })
    }

    private static func removeEmptyContainers(in doc: Document) throws {
        guard let body = doc.body() else { return }
        let candidates = try body.select("div, section, p, span, figure, ul, ol").array().reversed()
        for element in candidates {
            let hasMedia = ((try? element.select("img, video, pre, code, table, hr").isEmpty()) == false)
            let text = ((try? element.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !hasMedia && text.isEmpty {
                try? element.remove()
            }
        }
    }

    private static func normalizeForComparison(_ value: String) -> String {
        value.lowercased()
            .replacingOccurrences(of: "[^a-z0-9 ]", with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
