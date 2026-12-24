import Foundation

public enum URLSanitizer {
    private static let trackingParams: Set<String> = [
        "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content",
        "utm_id", "fbclid", "gclid", "dclid", "msclkid", "mc_cid", "mc_eid",
        "yclid", "_hsenc", "_hsmi", "igshid", "ref", "ref_src", "ref_url"
    ]

    /// Strips known marketing and cross-site tracking parameters locally before fetching.
    public static func sanitize(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems,
              !queryItems.isEmpty else {
            return url
        }

        let filtered = queryItems.filter { item in
            let lower = item.name.lowercased()
            return !trackingParams.contains(lower) && !lower.hasPrefix("utm_")
        }

        components.queryItems = filtered.isEmpty ? nil : filtered
        return components.url ?? url
    }

    /// Deterministic positive integer ID for non-HN URLs (embedded links & Share Extension items)
    /// using 64-bit FNV-1a so cached archives remain addressable across app launches.
    public static func stableSyntheticID(for url: URL) -> Int {
        let canonical = sanitize(url).absoluteString
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in canonical.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        // Keep synthetic IDs cleanly separated from HN's real item ID range (~1..99_999_999)
        return Int(hash % 800_000_000) + 100_000_000
    }

    /// Extracts a Hacker News item ID from `news.ycombinator.com/item?id=<id>` or `threadbare://story/<id>`.
    public static func extractHackerNewsItemID(from url: URL) -> Int? {
        if url.scheme?.lowercased() == "threadbare", url.host?.lowercased() == "story" {
            let segments = url.pathComponents.filter { $0 != "/" }
            if segments.count == 1, let id = Int(segments[0]), id > 0 {
                return id
            }
            return nil
        }
        guard let host = url.host?.lowercased(),
              host == "news.ycombinator.com" || host == "ycombinator.com" || host == "www.ycombinator.com",
              url.path.lowercased().hasPrefix("/item"),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let idString = components.queryItems?.first(where: { $0.name.lowercased() == "id" })?.value,
              let id = Int(idString), id > 0 else {
            return nil
        }
        return id
    }

    /// Extracts a 1-indexed PDF page number from fragments like `#page=149` or `#page=12&zoom=auto`.
    public static func extractPDFPageNumber(from url: URL) -> Int? {
        guard let fragment = url.fragment, !fragment.isEmpty else { return nil }
        for part in fragment.split(separator: "&") {
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2, pair[0].lowercased() == "page", let page = Int(pair[1]), page >= 1 {
                return page
            }
        }
        return nil
    }
}

/// Extracts external article URLs embedded in Hacker News post bodies (`story.textHTML`),
/// such as multi-source news threads or Show/Ask HN posts referencing outside writeups.
public enum EmbeddedLinkExtractor {
    public static func extractArticleLinks(
        from textHTML: String?,
        excluding primaryURL: URL? = nil,
        maxCount: Int = 5
    ) -> [URL] {
        guard let textHTML, !textHTML.isEmpty else { return [] }

        let decoded = textHTML
            .replacingOccurrences(of: "&#x2F;", with: "/")
            .replacingOccurrences(of: "&amp;", with: "&")

        let candidates = extractHrefURLs(from: decoded) + extractBareURLs(from: decoded)
        let excludedCanonical = primaryURL.map { URLSanitizer.sanitize($0).absoluteString.lowercased() }
        var seen = Set<String>()
        var results: [URL] = []

        for url in candidates {
            guard let host = url.host?.lowercased(),
                  host != "news.ycombinator.com",
                  !host.hasSuffix(".ycombinator.com") else { continue }
            let key = url.absoluteString.lowercased()
            guard key != excludedCanonical, seen.insert(key).inserted else { continue }
            results.append(url)
            if results.count >= maxCount { break }
        }
        return results
    }

    private static func extractHrefURLs(from decoded: String) -> [URL] {
        guard let regex = try? NSRegularExpression(pattern: #"href=["'](https?://[^"']+)["']"#, options: .caseInsensitive) else {
            return []
        }
        let range = NSRange(decoded.startIndex..<decoded.endIndex, in: decoded)
        return regex.matches(in: decoded, range: range).compactMap { match in
            guard match.numberOfRanges > 1,
                  let swiftRange = Range(match.range(at: 1), in: decoded),
                  let url = URL(string: String(decoded[swiftRange])) else { return nil }
            return URLSanitizer.sanitize(url)
        }
    }

    private static func extractBareURLs(from decoded: String) -> [URL] {
        // Strip `<a ...>...</a>` elements first so HN's truncated display text never becomes a bogus URL
        let withoutAnchors = decoded.replacingOccurrences(
            of: #"(?s)<a\b[^>]*>.*?</a>"#,
            with: " ",
            options: [.regularExpression, .caseInsensitive]
        )
        guard let regex = try? NSRegularExpression(pattern: #"https?://[^\s<>"')\]}>]+"#, options: .caseInsensitive) else {
            return []
        }
        let range = NSRange(withoutAnchors.startIndex..<withoutAnchors.endIndex, in: withoutAnchors)
        return regex.matches(in: withoutAnchors, range: range).compactMap { match in
            guard let swiftRange = Range(match.range(at: 0), in: withoutAnchors) else { return nil }
            let raw = String(withoutAnchors[swiftRange])
            guard !raw.hasSuffix("..."), !raw.hasSuffix("…") else { return nil }
            let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)"))
            return URL(string: cleaned).map(URLSanitizer.sanitize)
        }
    }
}
