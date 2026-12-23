import Foundation
import HNCore
import SwiftSoup

public enum SocialPostPlatform: String, Sendable, Equatable {
    case xTwitter = "X"
    case bluesky = "Bluesky"
}

public struct SocialPostTarget: Sendable, Equatable {
    public let platform: SocialPostPlatform
    public let handle: String
    public let postID: String
    public let originalURL: URL
}

public struct SocialPostPayload: Sendable {
    public let title: String
    public let byline: String?
    public let excerpt: String?
    public let html: String
    public let plainText: String
    public let baseURL: URL
}

/// First-class offline archiver for direct social media links (X/Twitter status URLs via official oEmbed,
/// Bluesky posts & self-threads via official public ATProto API) plus explicit unsupported-platform detection.
public enum SocialPostArchiver {
    private static let blockedSocialDomains: [(suffix: String, displayName: String)] = [
        ("x.com", "X.com"),
        ("twitter.com", "X (Twitter)"),
        ("reddit.com", "Reddit"),
        ("instagram.com", "Instagram"),
        ("tiktok.com", "TikTok"),
        ("facebook.com", "Facebook"),
        ("fb.com", "Facebook"),
        ("threads.net", "Threads"),
        ("threads.com", "Threads"),
        ("linkedin.com", "LinkedIn")
    ]

    /// Returns a clean display name for domains known to block full offline extraction
    /// (used to render an explicit "Unsupported Source" view rather than a blank screen).
    public static func unsupportedPlatformName(for url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        for entry in blockedSocialDomains where host == entry.suffix || host.hasSuffix(".\(entry.suffix)") {
            return entry.displayName
        }
        return nil
    }

    public static func parseTarget(from url: URL) -> SocialPostTarget? {
        guard let host = url.host?.lowercased() else { return nil }
        let segments = url.pathComponents.filter { $0 != "/" }

        if ["x.com", "www.x.com", "mobile.x.com", "twitter.com", "www.twitter.com", "mobile.twitter.com"].contains(host),
           segments.count >= 3,
           segments[1].lowercased() == "status" || segments[1].lowercased() == "statuses",
           !segments[0].isEmpty,
           segments[2].allSatisfy(\.isNumber), !segments[2].isEmpty {
            return SocialPostTarget(
                platform: .xTwitter,
                handle: segments[0],
                postID: segments[2],
                originalURL: url
            )
        }

        if ["bsky.app", "www.bsky.app"].contains(host),
           segments.count >= 4,
           segments[0].lowercased() == "profile",
           segments[2].lowercased() == "post",
           !segments[1].isEmpty, !segments[3].isEmpty {
            return SocialPostTarget(
                platform: .bluesky,
                handle: segments[1],
                postID: segments[3],
                originalURL: url
            )
        }
        return nil
    }

    public static func fetchPayload(
        for target: SocialPostTarget,
        fallbackTitle: String,
        session: URLSession,
        settings: DownloadSettings
    ) async -> SocialPostPayload? {
        switch target.platform {
        case .xTwitter:
            if let expanded = await fetchExpandedXThread(
                target: target, fallbackTitle: fallbackTitle, session: session, settings: settings
            ) {
                return expanded
            }
            return await fetchTwitterOEmbed(target: target, fallbackTitle: fallbackTitle, session: session, settings: settings)
        case .bluesky:
            return await fetchBlueskyThread(target: target, fallbackTitle: fallbackTitle, session: session, settings: settings)
        }
    }

    public static func parseTwitterOEmbedJSON(
        _ data: Data,
        target: SocialPostTarget,
        fallbackTitle: String
    ) -> SocialPostPayload? {
        guard let decoded = try? JSONDecoder().decode(TwitterOEmbedResponse.self, from: data),
              !decoded.html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        guard let doc = try? SwiftSoup.parseBodyFragment(decoded.html) else { return nil }
        _ = try? doc.select("script").remove()
        TweetCardFormatter.formatEmbeddedTweets(in: doc)
        let formattedHTML = (try? doc.body()?.html()) ?? decoded.html
        let plain = ((try? doc.body()?.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plain.isEmpty else { return nil }

        let author = decoded.authorName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let byline = (author?.isEmpty == false) ? "\(author!) (@\(target.handle)) · X" : "@\(target.handle) · X"
        let title = fallbackTitle.isEmpty ? "Post by @\(target.handle)" : fallbackTitle
        return SocialPostPayload(
            title: title,
            byline: byline,
            excerpt: nil,
            html: formattedHTML,
            plainText: plain,
            baseURL: target.originalURL
        )
    }

    public static func parseBlueskyThreadJSON(
        _ data: Data,
        target: SocialPostTarget,
        fallbackTitle: String
    ) -> SocialPostPayload? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let thread = json["thread"] as? [String: Any] else { return nil }
        let posts = collectBlueskyAuthorThread(from: thread)
        guard !posts.isEmpty else { return nil }

        var cards: [String] = []
        var plainParts: [String] = []
        var primaryAuthor: String?
        var primaryHandle = target.handle

        for post in posts {
            guard let card = buildBlueskyCardData(from: post, target: target) else { continue }
            if primaryAuthor == nil {
                primaryAuthor = card.displayName
                primaryHandle = card.handle
            }
            plainParts.append(card.text)
            cards.append(renderBlueskyCard(card))
        }
        guard !cards.isEmpty else { return nil }

        let byline = "\(primaryAuthor ?? primaryHandle) (@\(primaryHandle)) · Bluesky"
        let title = fallbackTitle.isEmpty ? "Post by @\(primaryHandle)" : fallbackTitle
        return SocialPostPayload(
            title: title, byline: byline, excerpt: nil,
            html: cards.joined(separator: "\n"),
            plainText: plainParts.joined(separator: "\n\n"),
            baseURL: target.originalURL
        )
    }
    static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

private struct BlueskyCardData: Sendable {
    let displayName: String
    let handle: String
    let text: String
    let imageURLs: [String]
    let dateString: String?
    let permalink: String
}

private struct TwitterOEmbedResponse: Decodable, Sendable {
    let authorName: String?
    let html: String

    enum CodingKeys: String, CodingKey {
        case authorName = "author_name"
        case html
    }
}

private extension SocialPostArchiver {
    static func fetchTwitterOEmbed(
        target: SocialPostTarget,
        fallbackTitle: String,
        session: URLSession,
        settings: DownloadSettings
    ) async -> SocialPostPayload? {
        let canonical = "https://x.com/\(target.handle)/status/\(target.postID)"
        guard let encoded = canonical.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let apiURL = URL(string: "https://publish.twitter.com/oembed?url=\(encoded)&omit_script=true") else {
            return nil
        }
        var request = URLRequest(url: apiURL, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.allowsExpensiveNetworkAccess = !settings.wifiOnly
        request.allowsConstrainedNetworkAccess = !settings.respectLowDataMode

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }
        return parseTwitterOEmbedJSON(data, target: target, fallbackTitle: fallbackTitle)
    }

    static func fetchBlueskyThread(
        target: SocialPostTarget,
        fallbackTitle: String,
        session: URLSession,
        settings: DownloadSettings
    ) async -> SocialPostPayload? {
        let atURI = "at://\(target.handle)/app.bsky.feed.post/\(target.postID)"
        guard let encoded = atURI.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let apiURL = URL(string: "https://public.api.bsky.app/xrpc/app.bsky.feed.getPostThread?uri=\(encoded)&depth=6") else {
            return nil
        }
        var request = URLRequest(url: apiURL, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.allowsExpensiveNetworkAccess = !settings.wifiOnly
        request.allowsConstrainedNetworkAccess = !settings.respectLowDataMode

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }
        return parseBlueskyThreadJSON(data, target: target, fallbackTitle: fallbackTitle)
    }

    static func extractBlueskyImageURLs(from embed: [String: Any]?) -> [String] {
        guard let embed else { return [] }
        if let images = embed["images"] as? [[String: Any]] {
            return images.compactMap { ($0["fullsize"] as? String) ?? ($0["thumb"] as? String) }
        }
        if let media = embed["media"] as? [String: Any] {
            return extractBlueskyImageURLs(from: media)
        }
        return []
    }

    static func collectBlueskyAuthorThread(from thread: [String: Any]) -> [[String: Any]] {
        guard let rootPost = thread["post"] as? [String: Any] else { return [] }
        var posts: [[String: Any]] = [rootPost]
        let rootAuthorDID = (rootPost["author"] as? [String: Any])?["did"] as? String
        var current = thread
        while let replies = current["replies"] as? [[String: Any]],
              let selfReply = replies.first(where: {
                  (($0["post"] as? [String: Any])?["author"] as? [String: Any])?["did"] as? String == rootAuthorDID
              }),
              let replyPost = selfReply["post"] as? [String: Any],
              posts.count < 25 {
            posts.append(replyPost)
            current = selfReply
        }
        return posts
    }

    static func buildBlueskyCardData(from post: [String: Any], target: SocialPostTarget) -> BlueskyCardData? {
        guard let record = post["record"] as? [String: Any] else { return nil }
        let text = (record["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let author = post["author"] as? [String: Any]
        let rawName = (author?["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let handle = (author?["handle"] as? String) ?? target.handle
        let displayName = (rawName?.isEmpty == false) ? rawName! : "@\(handle)"
        let images = extractBlueskyImageURLs(from: post["embed"] as? [String: Any])
        guard !text.isEmpty || !images.isEmpty else { return nil }
        return BlueskyCardData(
            displayName: displayName, handle: handle, text: text,
            imageURLs: images, dateString: formatISOIfPossible((record["createdAt"] as? String) ?? ""),
            permalink: target.originalURL.absoluteString
        )
    }

    static func renderBlueskyCard(_ card: BlueskyCardData) -> String {
        let initial = card.displayName.first.map { String($0).uppercased() } ?? "B"
        let paragraphs = card.text
            .components(separatedBy: "\n\n")
            .map { "<p>\(escapeHTML($0).replacingOccurrences(of: "\n", with: "<br />"))</p>" }
            .joined()
        let imgTags = card.imageURLs.map { "<figure><img src=\"\(escapeHTML($0))\" alt=\"\" /></figure>" }.joined()
        let dateSpan = card.dateString.map { "<span class=\"tb-tweet-date\">\(escapeHTML($0))</span>" } ?? ""
        return """
        <blockquote class="tb-card tb-tweet">
          <div class="tb-tweet-top">
            <span class="tb-tweet-badge">\(escapeHTML(initial))</span>
            <div class="tb-tweet-identity">
              <span class="tb-tweet-name">\(escapeHTML(card.displayName))</span>
              <span class="tb-tweet-handle">@\(escapeHTML(card.handle))</span>
            </div>
            <span class="tb-tweet-logo">🦋</span>
          </div>
          <div class="tb-tweet-body">\(paragraphs)\(imgTags)</div>
          <div class="tb-tweet-meta">
            \(dateSpan)
            <a class="tb-tweet-permalink" href="\(escapeHTML(card.permalink))">View on Bluesky ↗</a>
          </div>
        </blockquote>
        """
    }

    static func formatISOIfPossible(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        guard let date = isoFrac.date(from: raw) ?? iso.date(from: raw) else { return nil }
        let fmt = DateFormatter()
        fmt.dateFormat = "MMM d, yyyy · h:mm a"
        return fmt.string(from: date)
    }
}
