import Foundation
import SwiftSoup

public struct ParsedTweet: Sendable, Equatable {
    public let displayName: String
    public let handle: String
    public let bodyHTML: String
    public let dateText: String?
    public let permalinkURL: URL?
}

/// Converts embedded Twitter / X oEmbed `<blockquote>` elements (including Space.com / FutureCDN
/// `.see-more` / `<figure>` wrappers and `cite="..."` quotes) into structured `.tb-card.tb-tweet`
/// `<blockquote>` cards that survive `Readability.js` cleanly.
public enum TweetCardFormatter {
    public static let preservedClasses: [String] = [
        "tb-tweet", "tb-tweet-top", "tb-tweet-badge", "tb-tweet-identity",
        "tb-tweet-name", "tb-tweet-handle", "tb-tweet-logo",
        "tb-tweet-body", "tb-tweet-meta", "tb-tweet-date", "tb-tweet-permalink"
    ]

    private static let placeholderHandles: Set<String> = [
        "cantworkitout", "i", "user", "twitter", "x", "status", "web"
    ]
    private static let tweetAttributionRegex = try? NSRegularExpression(
        pattern: #"(?:—|--)\s+.+\(@[A-Za-z0-9_]{1,30}\)"#
    )
    private static let authorHandleRegex = try? NSRegularExpression(
        pattern: #"(?:—|&mdash;|--|\u2014)\s*([^(@\n]{1,60}?)\s*\(@([A-Za-z0-9_]{1,30})\)"#
    )
    private static let trailingAttributionRegex = try? NSRegularExpression(
        pattern: #"\s*(?:—|--|\u2014)\s*[^(@\n]{1,60}\(@[A-Za-z0-9_]{1,30}\).*$"#
    )
    private static let bareTcoRegex = try? NSRegularExpression(
        pattern: #"\s*https?://t\.co/[A-Za-z0-9]+\b"#
    )

    /// Transforms any embedded Twitter/X posts inside `doc` into `.tb-card.tb-tweet` blockquotes.
    public static func formatEmbeddedTweets(in doc: Document) {
        let selector = "blockquote.twitter-tweet, blockquote[class*=twitter-tweet], [data-tweet-id], blockquote"
        let candidates = ((try? doc.select(selector).array()) ?? []).filter { !$0.hasClass("tb-tweet") }
        guard !candidates.isEmpty else { return }
        let handlesByStatusID = indexRealHandlesByStatusID(in: doc)

        for element in candidates where element.parent() != nil {
            guard isTweetElement(element),
                  let parsed = parseTweet(from: element, handlesByStatusID: handlesByStatusID) else { continue }
            let cardHTML = renderCardHTML(parsed)
            let replacementTarget = outermostTweetWrapper(for: element)
            _ = try? replacementTarget.after(cardHTML)
            try? replacementTarget.remove()
        }
    }

    public static func isTweetElement(_ element: Element) -> Bool {
        let className = ((try? element.className()) ?? "").lowercased()
        if className.contains("twitter-tweet") || element.hasAttr("data-tweet-id") {
            return true
        }
        guard element.tagName().lowercased() == "blockquote" else { return false }
        let cite = ((try? element.attr("cite")) ?? "").lowercased()
        if (cite.contains("twitter.com/") || cite.contains("x.com/")) && cite.contains("/status/") {
            return true
        }
        let html = (try? element.html()) ?? ""
        if html.contains("twitter.com/") || html.contains("x.com/") {
            return true
        }
        let text = (try? element.text()) ?? ""
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return tweetAttributionRegex?.firstMatch(in: text, range: range) != nil
    }

    public static func parseTweet(
        from element: Element,
        handlesByStatusID: [String: String] = [:]
    ) -> ParsedTweet? {
        let links = (try? element.select("a[href]").array()) ?? []
        let statusLink = links.last { link in
            let href = ((try? link.attr("href")) ?? "").lowercased()
            return (href.contains("twitter.com/") || href.contains("x.com/")) && href.contains("/status/")
        }

        let rawStatusURL = (try? statusLink?.attr("href")) ?? (try? element.attr("cite")) ?? ""
        let permalink = resolveCanonicalStatusURL(rawStatusURL, handlesByStatusID: handlesByStatusID)
        let dateFromLink = statusLink.flatMap { try? $0.text() }?.trimmingCharacters(in: .whitespacesAndNewlines)

        let fullText = ((try? element.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fullText.isEmpty else { return nil }

        let (displayName, handle) = extractAuthorAndHandle(from: fullText, statusURL: permalink)
        let bodyHTML = extractCleanBodyHTML(from: element, statusLink: statusLink)
        guard !bodyHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let dateText = (dateFromLink?.isEmpty == false && (dateFromLink?.count ?? 0) <= 40) ? dateFromLink : nil
        return ParsedTweet(
            displayName: displayName,
            handle: handle,
            bodyHTML: bodyHTML,
            dateText: dateText,
            permalinkURL: permalink
        )
    }

    /// Uses `<blockquote>` as the outer element so `Readability.js` preserves the full card verbatim.
    public static func renderCardHTML(_ tweet: ParsedTweet) -> String {
        let initial = String(tweet.displayName.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
        let safeInitial = escapeHTML(initial.isEmpty ? "X" : initial)
        let safeName = escapeHTML(tweet.displayName)
        let safeHandle = escapeHTML(tweet.handle.hasPrefix("@") ? tweet.handle : "@\(tweet.handle)")

        var footerParts: [String] = []
        if let dateText = tweet.dateText {
            footerParts.append("<span class=\"tb-tweet-date\">\(escapeHTML(dateText))</span>")
        }
        if let permalink = tweet.permalinkURL {
            let safeHref = escapeHTML(permalink.absoluteString)
            footerParts.append("<a class=\"tb-tweet-permalink\" href=\"\(safeHref)\">View on X &#8599;</a>")
        }
        let metaHTML = footerParts.isEmpty ? "" : "<p class=\"tb-tweet-meta\">\(footerParts.joined())</p>"

        return """
        <blockquote class="tb-card tb-tweet">
          <p class="tb-tweet-top">
            <span class="tb-tweet-badge">\(safeInitial)</span>
            <span class="tb-tweet-identity">
              <span class="tb-tweet-name">\(safeName)</span>
              <span class="tb-tweet-handle">\(safeHandle)</span>
            </span>
            <span class="tb-tweet-logo">&#120143;</span>
          </p>
          <div class="tb-tweet-body">\(tweet.bodyHTML)</div>
          \(metaHTML)
        </blockquote>
        """
    }
}

private extension TweetCardFormatter {
    /// Unwraps Space.com / FutureCDN `<div class="see-more"><figure><blockquote>` wrappers so
    /// `Readability.js` does not discard the tweet card inside a clipped wrapper.
    static func outermostTweetWrapper(for element: Element) -> Element {
        var target = element
        if let parent = target.parent(), parent.tagName().lowercased() == "figure", parent.children().size() == 1 {
            target = parent
        }
        if let grandParent = target.parent(), grandParent.tagName().lowercased() == "div" {
            let cls = ((try? grandParent.className()) ?? "").lowercased()
            if cls.contains("see-more") || cls.contains("twitter-embed") || cls.contains("social-embed") {
                target = grandParent
            }
        }
        return target
    }

    static func indexRealHandlesByStatusID(in doc: Document) -> [String: String] {
        var map: [String: String] = [:]
        let links = (try? doc.select("a[href*=/status/]").array()) ?? []
        for link in links {
            guard let href = try? link.attr("href"),
                  let (handle, statusID) = parseHandleAndStatusID(from: href),
                  !placeholderHandles.contains(handle.lowercased()) else { continue }
            map[statusID] = handle
        }
        return map
    }

    static func parseHandleAndStatusID(from rawURL: String) -> (String, String)? {
        guard let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased(),
              host.contains("twitter.com") || host.contains("x.com") else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 3, parts[1].lowercased() == "status" else { return nil }
        let statusID = parts[2].prefix(while: \.isNumber)
        guard !parts[0].isEmpty, !statusID.isEmpty else { return nil }
        return (parts[0], String(statusID))
    }

    static func resolveCanonicalStatusURL(_ raw: String, handlesByStatusID: [String: String]) -> URL? {
        guard let (rawHandle, statusID) = parseHandleAndStatusID(from: raw) else { return nil }
        let resolvedHandle = placeholderHandles.contains(rawHandle.lowercased())
            ? (handlesByStatusID[statusID] ?? rawHandle)
            : rawHandle
        return URL(string: "https://x.com/\(resolvedHandle)/status/\(statusID)")
    }

    static func extractAuthorAndHandle(from text: String, statusURL: URL?) -> (String, String) {
        if let regex = authorHandleRegex,
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
           let nameRange = Range(match.range(at: 1), in: text),
           let handleRange = Range(match.range(at: 2), in: text) {
            let name = String(text[nameRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            let handle = String(text[handleRange])
            return (name.isEmpty ? handle : name, "@\(handle)")
        }

        if let statusURL, let (handle, _) = parseHandleAndStatusID(from: statusURL.absoluteString),
           !placeholderHandles.contains(handle.lowercased()) {
            return (handle, "@\(handle)")
        }
        return ("X Post", "@x")
    }

    static func extractCleanBodyHTML(from element: Element, statusLink: Element?) -> String {
        guard let clone = element.copy() as? Element else { return "" }
        if let statusHref = try? statusLink?.attr("href"), !statusHref.isEmpty {
            let anchors = (try? clone.select("a[href]").array()) ?? []
            for anchor in anchors where (try? anchor.attr("href")) == statusHref {
                try? anchor.remove()
            }
        }
        let paragraphs = (try? clone.select("p").array()) ?? []
        if !paragraphs.isEmpty {
            for paragraph in paragraphs {
                stripRedundantShortLinks(in: paragraph)
            }
            let paragraphHTML = paragraphs.compactMap { pEl -> String? in
                let inner = stripBareTcoURLs(((try? pEl.html()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
                return inner.isEmpty ? nil : "<p>\(inner)</p>"
            }
            let imageHTML = ((try? clone.select("img").array()) ?? []).compactMap { try? $0.outerHtml() }
            return (paragraphHTML + imageHTML).joined(separator: "\n")
        }

        var plain = ((try? clone.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let regex = trailingAttributionRegex {
            plain = regex.stringByReplacingMatches(in: plain, range: NSRange(plain.startIndex..<plain.endIndex, in: plain), withTemplate: "")
        }
        plain = stripBareTcoURLs(plain)
        return plain.isEmpty ? "" : "<p>\(escapeHTML(plain))</p>"
    }

    static func stripRedundantShortLinks(in paragraph: Element) {
        let anchors = (try? paragraph.select("a").array()) ?? []
        for anchor in anchors {
            let text = ((try? anchor.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if text.hasPrefix("pic.twitter.com/") || text.hasPrefix("pic.x.com/") {
                try? anchor.remove()
            }
        }
    }

    static func stripBareTcoURLs(_ text: String) -> String {
        guard let regex = bareTcoRegex else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
