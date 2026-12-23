import Foundation
import SwiftSoup

public struct ParsedTweet: Sendable, Equatable {
    public let displayName: String
    public let handle: String
    public let bodyHTML: String
    public let dateText: String?
    public let permalinkURL: URL?
}

/// Converts embedded Twitter / X oEmbed `<blockquote>` elements (and generic X status quotes)
/// into structured, Apple News-style `.tb-tweet` cards with monogram avatar, author + `@handle`,
/// clean body copy, date footer, and tracking-stripped permalink.
public enum TweetCardFormatter {
    public static let preservedClasses: [String] = [
        "tb-tweet", "tb-tweet-header", "tb-tweet-avatar", "tb-tweet-author",
        "tb-tweet-name", "tb-tweet-handle", "tb-tweet-logo",
        "tb-tweet-body", "tb-tweet-footer", "tb-tweet-date", "tb-tweet-permalink"
    ]

    /// Transforms any embedded Twitter/X posts inside `doc` into `.tb-card.tb-tweet` markup.
    public static func formatEmbeddedTweets(in doc: Document) {
        let selector = "blockquote.twitter-tweet, blockquote[class*=twitter-tweet], [data-tweet-id], blockquote"
        let candidates = (try? doc.select(selector).array()) ?? []

        for element in candidates where element.parent() != nil {
            if element.hasClass("tb-tweet") { continue }
            guard isTweetElement(element), let parsed = parseTweet(from: element) else { continue }
            let cardHTML = renderCardHTML(parsed)
            _ = try? element.after(cardHTML)
            try? element.remove()
        }
    }

    public static func isTweetElement(_ element: Element) -> Bool {
        let className = ((try? element.className()) ?? "").lowercased()
        if className.contains("twitter-tweet") || element.hasAttr("data-tweet-id") {
            return true
        }
        guard element.tagName().lowercased() == "blockquote" else { return false }
        let html = (try? element.html()) ?? ""
        if html.contains("twitter.com/") || html.contains("x.com/") {
            return true
        }
        let text = (try? element.text()) ?? ""
        return text.range(of: #"(?:—|--)\s+.+\(@[A-Za-z0-9_]{1,30}\)"#, options: .regularExpression) != nil
    }

    public static func parseTweet(from element: Element) -> ParsedTweet? {
        let links = (try? element.select("a[href]").array()) ?? []
        let statusLink = links.last { link in
            let href = ((try? link.attr("href")) ?? "").lowercased()
            return (href.contains("twitter.com/") || href.contains("x.com/")) && href.contains("/status/")
        }

        let permalink = statusLink.flatMap { cleanStatusURL((try? $0.attr("href")) ?? "") }
        let dateFromLink = statusLink.flatMap { try? $0.text() }?.trimmingCharacters(in: .whitespacesAndNewlines)

        let fullText = ((try? element.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fullText.isEmpty else { return nil }

        let (displayName, handle) = extractAuthorAndHandle(from: fullText, statusURL: permalink)
        let bodyHTML = extractCleanBodyHTML(from: element, statusLink: statusLink)
        guard !bodyHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let dateText = (dateFromLink?.isEmpty == false && dateFromLink?.count ?? 0 <= 40) ? dateFromLink : nil
        return ParsedTweet(
            displayName: displayName,
            handle: handle,
            bodyHTML: bodyHTML,
            dateText: dateText,
            permalinkURL: permalink
        )
    }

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
        let footerHTML = footerParts.isEmpty ? "" : "<div class=\"tb-tweet-footer\">\(footerParts.joined())</div>"

        return """
        <div class="tb-card tb-tweet">
          <div class="tb-tweet-header">
            <span class="tb-tweet-avatar">\(safeInitial)</span>
            <div class="tb-tweet-author">
              <span class="tb-tweet-name">\(safeName)</span>
              <span class="tb-tweet-handle">\(safeHandle)</span>
            </div>
            <span class="tb-tweet-logo">&#120143;</span>
          </div>
          <div class="tb-tweet-body">\(tweet.bodyHTML)</div>
          \(footerHTML)
        </div>
        """
    }
}

private extension TweetCardFormatter {
    static func extractAuthorAndHandle(from text: String, statusURL: URL?) -> (String, String) {
        let pattern = #"(?:—|&mdash;|--|\u2014)\s*([^(@\n]{1,60}?)\s*\(@([A-Za-z0-9_]{1,30})\)"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
           let nameRange = Range(match.range(at: 1), in: text),
           let handleRange = Range(match.range(at: 2), in: text) {
            let name = String(text[nameRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            let handle = String(text[handleRange])
            return (name.isEmpty ? handle : name, "@\(handle)")
        }

        if let statusURL {
            let parts = statusURL.pathComponents.filter { $0 != "/" }
            if let first = parts.first, !first.isEmpty, first.lowercased() != "i" {
                return (first, "@\(first)")
            }
        }
        return ("X Post", "@x")
    }

    static func extractCleanBodyHTML(from element: Element, statusLink: Element?) -> String {
        guard let clone = element.copy() as? Element else { return "" }
        let paragraphs = (try? clone.select("p").array()) ?? []

        if !paragraphs.isEmpty {
            for paragraph in paragraphs {
                stripRedundantPicLinks(in: paragraph)
            }
            let paragraphHTML = paragraphs.compactMap { pEl -> String? in
                let inner = ((try? pEl.html()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return inner.isEmpty ? nil : "<p>\(inner)</p>"
            }
            let imageHTML = ((try? clone.select("img").array()) ?? []).compactMap { try? $0.outerHtml() }
            return (paragraphHTML + imageHTML).joined(separator: "\n")
        }

        // Fallback if tweet wasn't wrapped in `<p>`: strip attribution suffix from plain text
        if let statusHref = try? statusLink?.attr("href"), !statusHref.isEmpty {
            _ = try? clone.select("a[href=\"\(statusHref)\"]").remove()
        }
        var plain = ((try? clone.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        plain = plain.replacingOccurrences(
            of: #"\s*(?:—|--|\u2014)\s*[^(@\n]{1,60}\(@[A-Za-z0-9_]{1,30}\).*$"#,
            with: "",
            options: .regularExpression
        )
        return plain.isEmpty ? "" : "<p>\(escapeHTML(plain))</p>"
    }

    static func stripRedundantPicLinks(in paragraph: Element) {
        let anchors = (try? paragraph.select("a").array()) ?? []
        for anchor in anchors {
            let text = ((try? anchor.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if text.hasPrefix("pic.twitter.com/") || text.hasPrefix("pic.x.com/") {
                try? anchor.remove()
            }
        }
    }

    static func cleanStatusURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.scheme = "https"
        if comps.host?.lowercased().contains("twitter.com") == true {
            comps.host = "x.com"
        }
        comps.query = nil
        comps.fragment = nil
        return comps.url
    }

    static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
