import Foundation
import SwiftSoup

/// Structural post-Readability editorial polish:
/// - Normalizes glued editorial timestamps (`Dec. 22, 2026Updated 9:59 p.m. ET` -> `Dec. 22, 2026 · Updated 9:59 p.m. ET`)
/// - Strips trailing "Related Articles", "More from ...", "Share this", and link-farm footer blocks (e.g. EFF)
/// - Groups live-blog timestamp entries and embedded tweets into themed `.tb-card` / `.tb-social` bounding boxes
extension ArticleHTMLSanitizer {
    private static let junkSectionPrefixes: [String] = [
        "related articles", "related posts", "related stories", "related updates",
        "related content", "related reading", "related links", "related topics", "related issues",
        "more from ", "more stories", "more news", "read more", "read next", "recommended",
        "further reading", "popular posts", "trending now", "share this", "share it",
        "join eff", "donate to", "support our work", "support eff", "filed under",
        "sign up for", "subscribe to", "newsletter", "about the author", "topics", "tags"
    ]

    /// Fixes concatenated dates/times where inline CSS spacing was lost (e.g. `Dec. 22, 2026Updated 9:59 p.m. ET`).
    public static func normalizeEditorialTimestamps(in doc: Document) throws {
        guard let body = doc.body() else { return }
        let patterns: [(String, String)] = [
            (#"(\b\d{4})(Updated|Published|Modified|Posted|Edited)\b"#, "$1 · $2"),
            (#"(\d{1,2}:\d{2}\s*(?:a\.?m\.?|p\.?m\.?|AM|PM)(?:\s*[A-Z]{2,4})?)(Updated|Published|Modified)\b"#, "$1 · $2"),
            (#"([A-Z][a-z]{2,8}\.?\s+\d{1,2},\s*\d{4})(\d{1,2}:\d{2})"#, "$1 · $2"),
            (#"(Updated|Published|Modified)(\d{1,2}:\d{2})"#, "$1 $2")
        ]

        let elements = try body.select("p, time, div, span")
        for element in elements.array() {
            // Only mutate leaf text blocks (avoid clobbering links or nested markup)
            guard element.children().isEmpty() || (try? element.select("a, img, pre, code").isEmpty()) == true else {
                continue
            }
            let original = ((try? element.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard original.count >= 12, original.count <= 160 else { continue }
            var updated = original
            for (pattern, replacement) in patterns {
                updated = updated.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
            }
            if updated != original {
                _ = try? element.text(updated)
            }
        }
    }

    /// Removes "Related Articles", "More from ...", "Share this", and trailing link-list noise
    /// that survives Readability on sites like EFF, newsrooms, and blogs.
    public static func stripTrailingJunkSections(in doc: Document) throws {
        guard let body = doc.body() else { return }
        let headings = try body.select("h1, h2, h3, h4, h5, h6, strong, p, div, dt").array()

        for heading in headings where heading.parent() != nil {
            let text = ((try? heading.text()) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: #"[:\s]+$"#, with: "", options: .regularExpression)
            guard !text.isEmpty, text.count <= 48 else { continue }
            guard matchesJunkHeading(text) else { continue }

            // If this heading is the first element inside a small section/div/aside, remove the whole container
            if let parent = heading.parent(),
               ["section", "div", "aside", "nav"].contains(parent.tagName().lowercased()),
               parent != body,
               parent.children().first() == heading {
                let parentTextLen = ((try? parent.text()) ?? "").count
                if parentTextLen < 1_600 {
                    try? parent.remove()
                    continue
                }
            }

            // Otherwise remove the heading and any immediately following trailing link lists / promo blocks
            var cursor = try? heading.nextElementSibling()
            try? heading.remove()
            var removedSiblings = 0
            while let sibling = cursor, removedSiblings < 8 {
                let next = try? sibling.nextElementSibling()
                if isJunkFollowingBlock(sibling) {
                    try? sibling.remove()
                    removedSiblings += 1
                    cursor = next
                } else {
                    break
                }
            }
        }
    }

    /// Enhances visual section boundaries after Readability:
    /// 1. Tags embedded Twitter/X/social blockquotes with `.tb-card.tb-social`.
    /// 2. Wraps live-blog timestamp-delimited updates (like Space.com) into `.tb-card.tb-live-entry` cards.
    public static func structureCardsAndSocialPosts(in doc: Document) throws {
        guard let body = doc.body() else { return }

        // 1. Tag social/tweet blockquotes even if Readability stripped their original classes
        let blockquotes = try body.select("blockquote").array()
        for quote in blockquotes {
            let html = (try? quote.html()) ?? ""
            let text = (try? quote.text()) ?? ""
            let isSocial = html.contains("twitter.com/") || html.contains("x.com/")
                || html.contains("bsky.app/") || text.range(of: #"—\s+.+\(@[A-Za-z0-9_]+\)"#, options: .regularExpression) != nil
            if isSocial {
                _ = try? quote.addClass("tb-card")
                _ = try? quote.addClass("tb-social")
            }
        }

        // 2. Group timestamp-delimited live-blog entries into themed cards
        try groupTimestampedLiveEntries(in: body)
    }

    private static func groupTimestampedLiveEntries(in body: Element) throws {
        // Find the deepest single wrapper if Readability wrapped everything in one `<div id="readability-page-1"><div>...</div></div>`
        var container = body
        while container.children().size() == 1,
              let onlyChild = container.children().first(),
              ["div", "section", "article"].contains(onlyChild.tagName().lowercased()),
              !onlyChild.hasClass("tb-card") {
            container = onlyChild
        }

        let children = container.children().array()
        let timestampIndices = children.enumerated().compactMap { idx, element -> Int? in
            isStandaloneFormattedTimestamp(element) ? idx : nil
        }
        guard timestampIndices.count >= 2 else { return }

        var groups: [[Element]] = []
        for (pos, startIdx) in timestampIndices.enumerated() {
            let endIdx = pos + 1 < timestampIndices.count ? timestampIndices[pos + 1] : children.count
            guard startIdx < endIdx else { continue }
            groups.append(Array(children[startIdx..<endIdx]))
        }

        for group in groups {
            guard let first = group.first else { continue }
            let card = Element(Tag("section"), "")
            _ = try? card.addClass("tb-card")
            _ = try? card.addClass("tb-live-entry")

            let timeText = ((try? first.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let timeBadge = Element(Tag("div"), "")
            _ = try? timeBadge.addClass("tb-entry-time")
            _ = try? timeBadge.text(timeText)
            _ = try? card.appendChild(timeBadge)

            _ = try? first.before(card)
            try? first.remove()
            for member in group.dropFirst() {
                _ = try? card.appendChild(member)
            }
        }
    }

    private static func isStandaloneFormattedTimestamp(_ element: Element) -> Bool {
        let tag = element.tagName().lowercased()
        guard ["p", "time", "div", "span"].contains(tag), element.children().size() <= 1 else { return false }
        let text = ((try? element.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 14, text.count <= 42 else { return false }
        let pattern = #"^[A-Z][a-z]{2,8}\.?\s+\d{1,2},\s*\d{4}\s*·\s*\d{1,2}:\d{2}\s*(?:AM|PM|a\.m\.|p\.m\.)$"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func matchesJunkHeading(_ normalized: String) -> Bool {
        junkSectionPrefixes.contains { prefix in
            normalized == prefix || normalized.hasPrefix(prefix)
        }
    }

    private static func isJunkFollowingBlock(_ element: Element) -> Bool {
        let tag = element.tagName().lowercased()
        if ["ul", "ol", "hr", "nav", "aside"].contains(tag) { return true }
        let text = ((try? element.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return true }
        let linkTextLen = ((try? element.select("a").text()) ?? "").count
        let linkRatio = Double(linkTextLen) / Double(max(1, text.count))
        return linkRatio >= 0.55 || text.count < 160
    }
}
