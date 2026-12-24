import Foundation

/// Rich X / Twitter status & thread fetcher using FxTwitter's public v2 JSON API
/// (with automatic fallback to official `publish.twitter.com/oembed` in `SocialPostArchiver`):
/// - Reconstructs the connected parent reply chain + self-thread in chronological order
/// - Downloads full-resolution tweet photos (and opt-in MP4 video slots)
/// - Renders quoted tweets cleanly inside the parent card
extension SocialPostArchiver {
    static func fetchExpandedXThread(
        target: SocialPostTarget,
        fallbackTitle: String,
        session: URLSession,
        settings: DownloadSettings
    ) async -> SocialPostPayload? {
        guard let root = await fetchFXStatus(id: target.postID, session: session, settings: settings) else {
            return nil
        }

        // Walk up to 5 parent tweets if this tweet is part of a reply/thread chain.
        var parents: [FXTweetNode] = []
        var visited: Set<String> = [root.status.id]
        var nextParentID = root.status.replyingToPostID
        while let parentID = nextParentID, parents.count < 5, visited.insert(parentID).inserted {
            guard let parentResp = await fetchFXStatus(id: parentID, session: session, settings: settings) else { break }
            parents.insert(parentResp.status, at: 0)
            nextParentID = parentResp.status.replyingToPostID
        }

        var orderedTweets: [FXTweetNode] = parents + [root.status]
        for threadTweet in root.thread where visited.insert(threadTweet.id).inserted {
            orderedTweets.append(threadTweet)
        }

        let html = renderXThreadHTML(
            tweets: orderedTweets,
            linkedID: root.status.id,
            originalURL: target.originalURL,
            includeVideoSlots: settings.enableOfflineVideoDownloads
        )
        let plainParts = orderedTweets.map { node -> String in
            var pieces = ["@\(node.handle): \(node.text)"]
            if let quoted = node.quoted {
                pieces.append("Quoted @\(quoted.handle): \(quoted.text)")
            }
            return pieces.joined(separator: "\n")
        }
        let plainText = plainParts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plainText.isEmpty else { return nil }

        let primary = root.status
        let byline = "\(primary.authorName) (@\(primary.handle)) · X"
        let title = fallbackTitle.isEmpty ? "Post by @\(primary.handle)" : fallbackTitle
        return SocialPostPayload(
            title: title,
            byline: byline,
            excerpt: nil,
            html: html,
            plainText: plainText,
            baseURL: target.originalURL
        )
    }

    public static func parseFXTwitterV2JSON(_ data: Data) -> (status: FXTweetNode, thread: [FXTweetNode])? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let rawStatus = (json["status"] as? [String: Any]) ?? (json["tweet"] as? [String: Any])
        guard let rawStatus, let status = parseFXTweetNode(rawStatus) else { return nil }
        let threadArray = (json["thread"] as? [[String: Any]]) ?? []
        let thread = threadArray.compactMap(parseFXTweetNode)
        return (status, thread)
    }
}

public struct FXTweetNode: Sendable {
    public let id: String
    public let authorName: String
    public let handle: String
    public let text: String
    public let photoURLs: [String]
    public let videoURL: String?
    public let videoThumbnailURL: String?
    public let dateString: String?
    public let permalink: String
    public let repliesCount: Int
    public let repostsCount: Int
    public let likesCount: Int
    public let replyingToPostID: String?
    public let quoted: FXQuotedTweet?
}

public struct FXQuotedTweet: Sendable {
    public let authorName: String
    public let handle: String
    public let text: String
    public let photoURLs: [String]
}

private extension SocialPostArchiver {
    static func fetchFXStatus(
        id: String,
        session: URLSession,
        settings: DownloadSettings
    ) async -> (status: FXTweetNode, thread: [FXTweetNode])? {
        guard let id = id.trimmingCharacters(in: .whitespacesAndNewlines) as String?,
              !id.isEmpty, id.allSatisfy(\.isNumber),
              let apiURL = URL(string: "https://api.fxtwitter.com/2/status/\(id)") else { return nil }
        var request = URLRequest(url: apiURL, timeoutInterval: 12)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("ThreadbareReader/1.0", forHTTPHeaderField: "User-Agent")
        request.allowsExpensiveNetworkAccess = !settings.wifiOnly
        request.allowsConstrainedNetworkAccess = !settings.respectLowDataMode
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }
        return parseFXTwitterV2JSON(data)
    }

    static func parseFXTweetNode(_ dict: [String: Any]) -> FXTweetNode? {
        guard let id = dict["id"] as? String, !id.isEmpty else { return nil }
        let author = dict["author"] as? [String: Any]
        let handle = (author?["screen_name"] as? String) ?? "x"
        let rawName = (author?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let authorName = (rawName?.isEmpty == false) ? rawName! : "@\(handle)"
        let text = ((dict["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let media = extractFXMedia(from: dict["media"] as? [String: Any])
        guard !text.isEmpty || !media.photos.isEmpty || media.videoURL != nil else { return nil }

        let dateString: String?
        if let timestamp = dict["created_timestamp"] as? Double {
            dateString = Date(timeIntervalSince1970: timestamp).formatted(
                Date.FormatStyle().month(.abbreviated).day().year().hour().minute()
            )
        } else {
            dateString = nil
        }

        let replyingToPostID: String?
        if let replyDict = dict["replying_to"] as? [String: Any],
           let rawReplyID = replyDict["post"] as? String,
           !rawReplyID.isEmpty, rawReplyID.allSatisfy(\.isNumber) {
            replyingToPostID = rawReplyID
        } else if let rawReplyID = dict["replying_to_status"] as? String,
                  !rawReplyID.isEmpty, rawReplyID.allSatisfy(\.isNumber) {
            replyingToPostID = rawReplyID
        } else {
            replyingToPostID = nil
        }

        let quoted = (dict["quote"] as? [String: Any]).flatMap(parseFXQuotedTweet)
        let rawPermalink = dict["url"] as? String
        let permalink = (rawPermalink.flatMap { isSafeHTTPURLString($0) ? $0 : nil }) ?? "https://x.com/\(handle)/status/\(id)"

        return FXTweetNode(
            id: id,
            authorName: authorName,
            handle: handle,
            text: text,
            photoURLs: media.photos,
            videoURL: media.videoURL,
            videoThumbnailURL: media.videoThumb,
            dateString: dateString,
            permalink: permalink,
            repliesCount: (dict["replies"] as? Int) ?? 0,
            repostsCount: (dict["reposts"] as? Int) ?? (dict["retweets"] as? Int) ?? 0,
            likesCount: (dict["likes"] as? Int) ?? 0,
            replyingToPostID: replyingToPostID,
            quoted: quoted
        )
    }

    static func parseFXQuotedTweet(_ dict: [String: Any]) -> FXQuotedTweet? {
        let author = dict["author"] as? [String: Any]
        let handle = (author?["screen_name"] as? String) ?? "x"
        let authorName = (author?["name"] as? String) ?? "@\(handle)"
        let text = ((dict["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let media = extractFXMedia(from: dict["media"] as? [String: Any])
        guard !text.isEmpty || !media.photos.isEmpty else { return nil }
        return FXQuotedTweet(authorName: authorName, handle: handle, text: text, photoURLs: media.photos)
    }

    struct FXMediaBundle: Sendable {
        let photos: [String]
        let videoURL: String?
        let videoThumb: String?
    }

    static func extractFXMedia(from media: [String: Any]?) -> FXMediaBundle {
        guard let media else { return FXMediaBundle(photos: [], videoURL: nil, videoThumb: nil) }
        var photos: [String] = []
        if let photoList = media["photos"] as? [[String: Any]] {
            photos = photoList.compactMap { $0["url"] as? String }
        } else if let all = media["all"] as? [[String: Any]] {
            photos = all.filter { ($0["type"] as? String) == "photo" }.compactMap { $0["url"] as? String }
        }

        var videoURL: String?
        var videoThumb: String?
        if let videos = media["videos"] as? [[String: Any]], let first = videos.first {
            videoThumb = first["thumbnail_url"] as? String
            if let variants = (first["formats"] as? [[String: Any]]) ?? (first["variants"] as? [[String: Any]]) {
                let mp4s = variants
                    .filter { ($0["container"] as? String) == "mp4" || ($0["content_type"] as? String) == "video/mp4" }
                    .compactMap { entry -> (url: String, bitrate: Int)? in
                        guard let url = entry["url"] as? String else { return nil }
                        return (url, (entry["bitrate"] as? Int) ?? 0)
                    }
                    .sorted { $0.bitrate < $1.bitrate }
                // Pick a crisp 720p-ish mid bitrate variant (<= ~2.5 Mbps) so videos stay compact offline.
                videoURL = (mp4s.last(where: { $0.bitrate <= 2_500_000 }) ?? mp4s.first)?.url
            }
            if videoURL == nil { videoURL = first["url"] as? String }
        }
        return FXMediaBundle(photos: photos, videoURL: videoURL, videoThumb: videoThumb)
    }

    static func renderXThreadHTML(
        tweets: [FXTweetNode],
        linkedID: String,
        originalURL: URL,
        includeVideoSlots: Bool
    ) -> String {
        var parts: [String] = ["<div class=\"tb-tweet-thread\">"]
        for (index, tweet) in tweets.enumerated() {
            if index > 0 {
                parts.append("<div class=\"tb-tweet-connector\"></div>")
            }
            parts.append(renderFXTweetCard(tweet, isLinked: tweet.id == linkedID, includeVideoSlots: includeVideoSlots))
        }
        parts.append("</div>")
        return parts.joined(separator: "\n")
    }

    static func renderFXTweetCard(_ tweet: FXTweetNode, isLinked: Bool, includeVideoSlots: Bool) -> String {
        let initial = tweet.authorName.first.map { String($0).uppercased() } ?? "X"
        let paragraphs = tweet.text
            .components(separatedBy: "\n\n")
            .map { "<p>\(escapeHTML($0).replacingOccurrences(of: "\n", with: "<br />"))</p>" }
            .joined()
        let imgTags = tweet.photoURLs.map { "<figure><img src=\"\(escapeHTML($0))\" alt=\"\" /></figure>" }.joined()
        let videoHTML = renderFXVideo(tweet: tweet, includeVideoSlots: includeVideoSlots)
        let quoteHTML = tweet.quoted.map(renderFXQuotedCard) ?? ""
        let dateSpan = tweet.dateString.map { "<span class=\"tb-tweet-date\">\(escapeHTML($0))</span>" } ?? ""
        let statsLine = formattedStats(replies: tweet.repliesCount, reposts: tweet.repostsCount, likes: tweet.likesCount)
        let statsHTML = statsLine.isEmpty ? "" : "<div class=\"tb-tweet-stats\">\(escapeHTML(statsLine))</div>"
        let linkLabel = isLinked ? "View Replies on X ↗" : "View on X ↗"
        return """
        <blockquote class="tb-card tb-tweet">
          <div class="tb-tweet-top">
            <span class="tb-tweet-badge">\(escapeHTML(initial))</span>
            <div class="tb-tweet-identity">
              <span class="tb-tweet-name">\(escapeHTML(tweet.authorName))</span>
              <span class="tb-tweet-handle">@\(escapeHTML(tweet.handle))</span>
            </div>
            <span class="tb-tweet-logo">𝕏</span>
          </div>
          <div class="tb-tweet-body">\(paragraphs)\(imgTags)\(videoHTML)\(quoteHTML)</div>
          \(statsHTML)
          <div class="tb-tweet-meta">
            \(dateSpan)
            <a class="tb-tweet-permalink" href="\(escapeHTML(tweet.permalink))">\(linkLabel)</a>
          </div>
        </blockquote>
        """
    }

    static func isSafeHTTPURLString(_ raw: String) -> Bool {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    static func renderFXVideo(tweet: FXTweetNode, includeVideoSlots: Bool) -> String {
        guard let videoURL = tweet.videoURL, isSafeHTTPURLString(videoURL) else { return "" }
        if includeVideoSlots {
            let safeSrc = escapeHTML(videoURL)
            let safePoster = escapeHTML((tweet.videoThumbnailURL.flatMap { isSafeHTTPURLString($0) ? $0 : nil }) ?? "")
            return """
            <figure class="tb-embed tb-embed-video tb-video-slot">
              <a class="tb-embed-link" href="\(safeSrc)" title="\(safePoster)">
                <span class="tb-embed-badge">▶ VIDEO · X</span>
                <p class="tb-embed-title">Watch Video</p>
                <span class="tb-embed-sub">Tap to watch online when connected</span>
              </a>
            </figure>
            """
        }
        let thumb = tweet.videoThumbnailURL.map { "<figure><img src=\"\(escapeHTML($0))\" alt=\"Video thumbnail\" /></figure>" } ?? ""
        return """
        \(thumb)
        <figure class="tb-embed tb-embed-video">
          <a class="tb-embed-link" href="\(escapeHTML(tweet.permalink))">
            <span class="tb-embed-badge">▶ VIDEO · X</span>
            <p class="tb-embed-title">Video on X</p>
            <span class="tb-embed-sub">Tap to watch online when connected</span>
          </a>
        </figure>
        """
    }

    static func renderFXQuotedCard(_ quote: FXQuotedTweet) -> String {
        let body = quote.text
            .components(separatedBy: "\n\n")
            .map { "<p>\(escapeHTML($0).replacingOccurrences(of: "\n", with: "<br />"))</p>" }
            .joined()
        let imgs = quote.photoURLs.map { "<figure><img src=\"\(escapeHTML($0))\" alt=\"\" /></figure>" }.joined()
        return """
        <div class="tb-tweet-quote">
          <div class="tb-tweet-identity">
            <span class="tb-tweet-name">\(escapeHTML(quote.authorName))</span>
            <span class="tb-tweet-handle">@\(escapeHTML(quote.handle))</span>
          </div>
          \(body)\(imgs)
        </div>
        """
    }

    static func formattedStats(replies: Int, reposts: Int, likes: Int) -> String {
        var parts: [String] = []
        if replies > 0 { parts.append("\(compactCount(replies)) replies") }
        if reposts > 0 { parts.append("\(compactCount(reposts)) reposts") }
        if likes > 0 { parts.append("\(compactCount(likes)) likes") }
        return parts.joined(separator: " · ")
    }

    static func compactCount(_ value: Int) -> String {
        if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fK", Double(value) / 1_000) }
        return "\(value)"
    }
}
