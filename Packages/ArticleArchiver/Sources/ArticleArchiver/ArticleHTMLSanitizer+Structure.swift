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

    private static let mediaNoiseExactStrings: Set<String> = [
        "video ad feedback", "ad feedback", "advertisement", "sponsored", "sponsored content",
        "skip ad", "now playing", "up next", "play video", "watch video", "replay", "replay video",
        "close ad", "mute", "unmute", "closed captions", "fullscreen", "exit fullscreen",
        "read more", "continue reading", "view comments", "show comments"
    ]

    private static let durationRegex = try? NSRegularExpression(
        pattern: #"^\d{1,2}:\d{2}(?::\d{2})?(?:\s*[·•|-]\s*source\s*:.*)?$"#,
        options: .caseInsensitive
    )

    private static let editorialTimestampRegexes: [(regex: NSRegularExpression, template: String)] = [
        (#"(\b\d{4})(Updated|Published|Modified|Posted|Edited)\b"#, "$1 · $2"),
        (#"(\d{1,2}:\d{2}\s*(?:a\.?m\.?|p\.?m\.?|AM|PM)(?:\s*[A-Z]{2,4})?)(Updated|Published|Modified)\b"#, "$1 · $2"),
        (#"([A-Z][a-z]{2,8}\.?\s+\d{1,2},\s*\d{4})(\d{1,2}:\d{2})"#, "$1 · $2"),
        (#"(Updated|Published|Modified)(\d{1,2}:\d{2})"#, "$1 $2")
    ].compactMap { pattern, template in
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        return (regex, template)
    }

    private static let trailingColonWhitespaceRegex = try? NSRegularExpression(pattern: #"[:\s]+$"#)
    private static let formattedTimestampRegex = try? NSRegularExpression(
        pattern: #"^[A-Z][a-z]{2,8}\.?\s+\d{1,2},\s*\d{4}\s*·\s*\d{1,2}:\d{2}\s*(?:AM|PM|a\.m\.|p\.m\.)$"#
    )

    /// Removes CNN/newsroom video-player UI strings (`Video Ad Feedback`, `Ad Feedback`, bare durations `4:06`,
    /// `4:06 · Source: CNN`) and immediately duplicated short video caption lines.
    public static func stripMediaPlayerAndAdNoise(in doc: Document) throws {
        guard let body = doc.body() else { return }
        let candidates = try body.select("p, div, span, figcaption").array()

        for element in candidates where element.parent() != nil {
            if !element.children().isEmpty() {
                guard (try? element.select("img, table, pre, blockquote").isEmpty()) == true else { continue }
            }
            let raw = ((try? element.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty, raw.count <= 80 else { continue }
            let lower = raw.lowercased()
            let lowerRange = NSRange(lower.startIndex..<lower.endIndex, in: lower)
            let isDurationOrSource = durationRegex?.firstMatch(in: lower, range: lowerRange) != nil
            let isMediaNoise = mediaNoiseExactStrings.contains(lower)
                || lower.hasPrefix("video ad feedback")
                || lower.hasPrefix("ad feedback")
                || isDurationOrSource
            if isMediaNoise {
                try? element.remove()
            }
        }

        // Deduplicate immediately consecutive identical short paragraphs (e.g. CNN repeated video titles)
        let paragraphs = try body.select("p").array()
        var previousText = ""
        for paragraph in paragraphs where paragraph.parent() != nil {
            let text = ((try? paragraph.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, text.count <= 160, text.lowercased() == previousText {
                try? paragraph.remove()
            } else {
                previousText = text.lowercased()
            }
        }
    }

    /// Wraps `<table>` elements in `<div class="tb-table-wrap">` so tables keep native `display: table`
    /// column alignment while still scrolling horizontally on compact screens without clipping headers.
    public static func wrapTablesForScrolling(in doc: Document) throws {
        guard let body = doc.body() else { return }
        let tables = try body.select("table").array()
        for table in tables {
            if let parent = table.parent(), parent.hasClass("tb-table-wrap") { continue }
            let wrapper = Element(Tag("div"), "")
            _ = try? wrapper.addClass("tb-table-wrap")
            _ = try? table.before(wrapper)
            _ = try? wrapper.appendChild(table)
        }
    }

    /// Fixes concatenated dates/times where inline CSS spacing was lost (e.g. `Dec. 22, 2026Updated 9:59 p.m. ET`).
    public static func normalizeEditorialTimestamps(in doc: Document) throws {
        guard let body = doc.body() else { return }
        let elements = try body.select("p, time, div, span")
        for element in elements.array() {
            // Only mutate leaf text blocks (avoid clobbering links or nested markup)
            guard element.children().isEmpty() || (try? element.select("a, img, pre, code").isEmpty()) == true else {
                continue
            }
            let original = ((try? element.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard original.count >= 12, original.count <= 160 else { continue }
            var updated = original
            for entry in editorialTimestampRegexes {
                let range = NSRange(updated.startIndex..<updated.endIndex, in: updated)
                updated = entry.regex.stringByReplacingMatches(in: updated, range: range, withTemplate: entry.template)
            }
            if updated != original {
                _ = try? element.text(updated)
            }
        }
    }

    /// Removes leading site navigation bars (`Home | Benchmarks | Categories | Atom Feed`),
    /// standalone header breadcrumb links (`VectorWare`, `Dispatches`), and duplicate linked titles
    /// at the top of Readability's extracted body without ever stripping real article prose.
    public static func stripLeadingNavAndBreadcrumbNoise(in doc: Document, articleTitle: String) throws {
        guard let body = doc.body() else { return }
        var container = body
        while container.children().size() == 1,
              let onlyChild = container.children().first(),
              ["div", "section", "article"].contains(onlyChild.tagName().lowercased()),
              !onlyChild.hasClass("tb-card"),
              !onlyChild.hasClass("tb-embed") {
            container = onlyChild
        }

        let normalizedTitle = normalizeForComparison(articleTitle)

        let leadingChildren = Array(container.children().array().prefix(8))
        for child in leadingChildren where child.parent() != nil {
            if (try? child.select("img, video, pre, table, blockquote, .tb-embed, .tb-card").isEmpty()) == false {
                break
            }
            let text = ((try? child.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }

            let links = (try? child.select("a").array()) ?? []
            let linkTextLen = links.reduce(0) { $0 + (((try? $1.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).count) }
            let nonLinkLen = max(0, text.count - linkTextLen)
            let linkRatio = Double(linkTextLen) / Double(max(1, text.count))

            // Stop as soon as we reach real article body prose.
            if nonLinkLen >= 85 { break }

            let normalizedText = normalizeForComparison(text)

            // 1. Duplicate title wrapped in `<p><a>Title</a></p>` or `<div><a>Title</a></div>`
            let isDuplicateTitle = normalizedText == normalizedTitle
                || (normalizedTitle.contains(normalizedText) && normalizedText.count >= 12)
            if !normalizedTitle.isEmpty, isDuplicateTitle {
                try? child.remove()
                continue
            }

            // 2. Multi-link horizontal nav bar (`Home | Benchmarks | Categories | Atom Feed`) or top nav `<ul>`
            let separatorCount = text.filter { "|·•/»›".contains($0) }.count
            let isTopNavBar = links.count >= 2 && text.count <= 200 && (linkRatio >= 0.65 || separatorCount >= 2)
            let isTopNavList = ["ul", "ol"].contains(child.tagName().lowercased()) && links.count >= 2 && linkRatio >= 0.75 && text.count <= 220

            // 3. Single short standalone nav/breadcrumb link at the very top (`VectorWare`, `Dispatches`, `Home`)
            let wordCount = text.split(whereSeparator: \.isWhitespace).count
            let hasSentencePunctuation = text.contains(".") || text.contains("!") || text.contains("?")
            let isShortNavLink = links.count == 1 && linkRatio >= 0.85 && wordCount <= 4 && text.count <= 45 && !hasSentencePunctuation

            if isTopNavBar || isTopNavList || isShortNavLink {
                try? child.remove()
                continue
            }

            // Short metadata line like "Posted on Tue 24 November 2026 under Mapping" can sit between nav and title;
            // allow scanning past one short metadata line, otherwise stop at body text.
            if text.count > 90 { break }
        }
    }

    /// Removes "Related Articles", "More from ...", "Share this", and trailing link-list noise
    /// that survives Readability on sites like EFF, newsrooms, and blogs.
    public static func stripTrailingJunkSections(in doc: Document) throws {
        guard let body = doc.body() else { return }
        let headings = try body.select("h1, h2, h3, h4, h5, h6, strong, p, div, dt").array()

        for heading in headings where heading.parent() != nil {
            let trimmed = ((try? heading.text()) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !trimmed.isEmpty, trimmed.count <= 56 else { continue }
            let text: String
            if let regex = trailingColonWhitespaceRegex {
                let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
                text = regex.stringByReplacingMatches(in: trimmed, range: range, withTemplate: "")
            } else {
                text = trimmed
            }
            guard !text.isEmpty, text.count <= 48 else { continue }
            guard matchesJunkHeading(text) else { continue }

            // If this heading is the first element inside a section/div/aside/nav, remove the entire container
            // ONLY when it does not wrap primary article content (>45% of body text).
            if let parent = heading.parent(),
               ["section", "div", "aside", "nav"].contains(parent.tagName().lowercased()),
               parent != body,
               parent.children().first() == heading {
                let totalBodyLen = max(1, ((try? body.text()) ?? "").count)
                let parentTextLen = ((try? parent.text()) ?? "").count
                let wrapsMainContent = totalBodyLen > 400 && Double(parentTextLen) / Double(totalBodyLen) > 0.45
                if !wrapsMainContent {
                    try? parent.remove()
                    continue
                }
            }

            // Otherwise remove the heading and following trailing teaser/link/card blocks
            var cursor = try? heading.nextElementSibling()
            try? heading.remove()
            let isRelatedListHeading = text.hasPrefix("related") || text.hasPrefix("more from") || text == "recommended"
            var removedSiblings = 0
            while let sibling = cursor, removedSiblings < 25 {
                let next = try? sibling.nextElementSibling()
                if isRelatedListHeading || isJunkFollowingBlock(sibling) {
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
    /// 1. Converts embedded Twitter/X blockquotes into rich `.tb-card.tb-tweet` cards and tags Bluesky/other social quotes.
    /// 2. Wraps live-blog timestamp-delimited updates (like Space.com) into `.tb-card.tb-live-entry` cards.
    public static func structureCardsAndSocialPosts(in doc: Document) throws {
        guard let body = doc.body() else { return }

        // 1. Format any embedded Twitter/X blockquotes into rich Tweet cards
        TweetCardFormatter.formatEmbeddedTweets(in: doc)

        // 2. Tag remaining non-X social blockquotes (e.g. Bluesky/Mastodon)
        let blockquotes = try body.select("blockquote").array()
        for quote in blockquotes {
            let html = (try? quote.html()) ?? ""
            if html.contains("bsky.app/") || html.contains("mastodon.") {
                _ = try? quote.addClass("tb-card")
                _ = try? quote.addClass("tb-post-card")
            }
        }

        // 3. Group timestamp-delimited live-blog entries into themed cards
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
        guard text.count >= 14, text.count <= 42, let regex = formattedTimestampRegex else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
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
