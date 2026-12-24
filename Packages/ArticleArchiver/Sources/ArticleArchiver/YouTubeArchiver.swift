import Foundation
import HNCore
import SwiftSoup

public struct YouTubeVideoTarget: Sendable, Equatable {
    public let videoID: String
    public let originalURL: URL

    public var watchURL: URL {
        URL(string: "https://www.youtube.com/watch?v=\(videoID)") ?? originalURL
    }
}

public struct YouTubeArchivePayload: Sendable {
    public let title: String
    public let byline: String?
    public let excerpt: String?
    public let html: String
    public let plainText: String
    public let thumbnailURL: URL?
    public let baseURL: URL
}

/// First-class offline archiver for YouTube links:
/// Fetches official oEmbed metadata, high-res offline thumbnail, video duration, full description,
/// and public timed-text captions (when available), then optionally runs on-device Apple Intelligence
/// to produce an offline summary & key takeaways alongside a clean watch-online card.
public enum YouTubeArchiver {
    public static func parseTarget(from url: URL) -> YouTubeVideoTarget? {
        guard let host = url.host?.lowercased() else { return nil }
        let segments = url.pathComponents.filter { $0 != "/" }

        if host == "youtu.be" || host == "www.youtu.be", let first = segments.first, isValidVideoID(first) {
            return YouTubeVideoTarget(videoID: first, originalURL: url)
        }

        guard ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com"].contains(host) else {
            return nil
        }

        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let vParam = comps.queryItems?.first(where: { $0.name == "v" })?.value,
           isValidVideoID(vParam) {
            return YouTubeVideoTarget(videoID: vParam, originalURL: url)
        }

        if segments.count >= 2,
           ["shorts", "live", "embed", "v"].contains(segments[0].lowercased()),
           isValidVideoID(segments[1]) {
            return YouTubeVideoTarget(videoID: segments[1], originalURL: url)
        }
        return nil
    }

    public static func fetchPayload(
        for target: YouTubeVideoTarget,
        fallbackTitle: String,
        session: URLSession,
        settings: DownloadSettings
    ) async -> YouTubeArchivePayload? {
        let oembed = await fetchOEmbed(for: target, session: session, settings: settings)
        let pageMeta = await fetchWatchPageMetadata(for: target, session: session, settings: settings)

        // If both oEmbed and watch-page metadata failed (e.g. offline, 404, or private video), fail cleanly.
        guard oembed != nil || pageMeta.durationSeconds != nil || pageMeta.description != nil || pageMeta.captionTrackURL != nil else {
            return nil
        }

        let title = oembed?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? (fallbackTitle.isEmpty ? "YouTube Video" : fallbackTitle)
        let channel = oembed?.authorName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let thumbnailURL = oembed?.thumbnailURL.flatMap(URL.init(string:))
            ?? URL(string: "https://i.ytimg.com/vi/\(target.videoID)/hqdefault.jpg")

        let transcript = await fetchCaptionTranscriptIfAvailable(
            captionURL: pageMeta.captionTrackURL,
            session: session,
            settings: settings
        )

        var aiSummary: VideoSummaryResult?
        if settings.enableOnDeviceIntelligenceCleaning {
            aiSummary = await ArticleIntelligenceCleaner.summarizeVideo(
                title: title,
                channel: channel,
                description: pageMeta.description,
                transcriptExcerpt: transcript
            )
        }

        let renderCtx = YouTubeRenderContext(
            target: target, title: title, channel: channel,
            durationSeconds: pageMeta.durationSeconds, thumbnailURL: thumbnailURL,
            summary: aiSummary, description: pageMeta.description, transcriptExcerpt: transcript
        )
        let html = buildReaderHTML(renderCtx)
        let byline = [channel, pageMeta.durationSeconds.map(formatDuration), "YouTube"]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")

        return YouTubeArchivePayload(
            title: title,
            byline: byline,
            excerpt: aiSummary?.summary ?? pageMeta.description.map { String($0.prefix(150)) },
            html: html,
            plainText: buildPlainText(title: title, summary: aiSummary, description: pageMeta.description),
            thumbnailURL: thumbnailURL,
            baseURL: target.watchURL
        )
    }

    public static func formatDuration(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let hours = clamped / 3600
        let mins = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }

    static func parseCaptionXML(_ xml: String) -> String? {
        guard let doc = try? SwiftSoup.parse(xml),
              let textNodes = try? doc.select("text").array(),
              !textNodes.isEmpty else { return nil }
        let joined = textNodes
            .compactMap { try? $0.text() }
            .map { $0.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard joined.count >= 40 else { return nil }
        return String(joined.prefix(4_500))
    }
}

private struct YouTubeOEmbedResponse: Decodable, Sendable {
    let title: String?
    let authorName: String?
    let thumbnailURL: String?

    enum CodingKeys: String, CodingKey {
        case title
        case authorName = "author_name"
        case thumbnailURL = "thumbnail_url"
    }
}

private struct YouTubeWatchMetadata: Sendable {
    let durationSeconds: Int?
    let description: String?
    let captionTrackURL: URL?
}

private struct YouTubeRenderContext: Sendable {
    let target: YouTubeVideoTarget
    let title: String
    let channel: String?
    let durationSeconds: Int?
    let thumbnailURL: URL?
    let summary: VideoSummaryResult?
    let description: String?
    let transcriptExcerpt: String?
}

private extension YouTubeArchiver {
    static func isValidVideoID(_ id: String) -> Bool {
        id.count >= 8 && id.count <= 16 && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    static func fetchOEmbed(
        for target: YouTubeVideoTarget,
        session: URLSession,
        settings: DownloadSettings
    ) async -> YouTubeOEmbedResponse? {
        guard let encoded = target.watchURL.absoluteString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://www.youtube.com/oembed?url=\(encoded)&format=json") else {
            return nil
        }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.allowsExpensiveNetworkAccess = !settings.wifiOnly
        request.allowsConstrainedNetworkAccess = !settings.respectLowDataMode
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }
        return try? JSONDecoder().decode(YouTubeOEmbedResponse.self, from: data)
    }

    static func fetchWatchPageMetadata(
        for target: YouTubeVideoTarget,
        session: URLSession,
        settings: DownloadSettings
    ) async -> YouTubeWatchMetadata {
        var request = URLRequest(url: target.watchURL, timeoutInterval: 15)
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.allowsExpensiveNetworkAccess = !settings.wifiOnly
        request.allowsConstrainedNetworkAccess = !settings.respectLowDataMode

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let html = String(bytes: data, encoding: .utf8) else {
            return YouTubeWatchMetadata(durationSeconds: nil, description: nil, captionTrackURL: nil)
        }

        let duration = extractRegexGroup(pattern: #""lengthSeconds":"(\d+)""#, in: html).flatMap(Int.init)
        let rawDesc = extractRegexGroup(pattern: #""shortDescription":"((?:[^"\\]|\\.)*)""#, in: html)
        let decodedDesc = rawDesc.flatMap(decodeJSONStringFragment)
            ?? extractMetaDescription(from: html)
        let captionURL = extractEnglishCaptionURL(from: html)
        return YouTubeWatchMetadata(durationSeconds: duration, description: decodedDesc, captionTrackURL: captionURL)
    }

    static func fetchCaptionTranscriptIfAvailable(
        captionURL: URL?,
        session: URLSession,
        settings: DownloadSettings
    ) async -> String? {
        guard let captionURL else { return nil }
        var request = URLRequest(url: captionURL, timeoutInterval: 10)
        request.allowsExpensiveNetworkAccess = !settings.wifiOnly
        request.allowsConstrainedNetworkAccess = !settings.respectLowDataMode
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let xml = String(bytes: data, encoding: .utf8) else {
            return nil
        }
        return parseCaptionXML(xml)
    }

    static func extractEnglishCaptionURL(from html: String) -> URL? {
        guard let range = html.range(of: #""captionTracks":\["#) else { return nil }
        let slice = String(html[range.lowerBound...].prefix(4_000))
        // Prefer an English caption track when multiple tracks exist; fall back to first verified YouTube caption track.
        let pattern = #""baseUrl":"((?:[^"\\]|\\.)*)"[^\}]{0,400}"languageCode":"([a-zA-Z-]+)""#
        var fallbackURL: URL?
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let matches = regex.matches(in: slice, range: NSRange(slice.startIndex..<slice.endIndex, in: slice))
            for match in matches where match.numberOfRanges > 2 {
                guard let urlRange = Range(match.range(at: 1), in: slice),
                      let langRange = Range(match.range(at: 2), in: slice),
                      let decoded = decodeJSONStringFragment(String(slice[urlRange])),
                      let candidate = validatedYouTubeCaptionURL(decoded) else { continue }
                let lang = String(slice[langRange]).lowercased()
                if lang == "en" || lang.hasPrefix("en-") {
                    return candidate
                }
                if fallbackURL == nil { fallbackURL = candidate }
            }
        }
        if let fallbackURL { return fallbackURL }
        guard let rawURL = extractRegexGroup(pattern: #""baseUrl":"((?:[^"\\]|\\.)*)""#, in: slice),
              let decoded = decodeJSONStringFragment(rawURL) else {
            return nil
        }
        return validatedYouTubeCaptionURL(decoded)
    }

    private static func validatedYouTubeCaptionURL(_ decoded: String) -> URL? {
        let candidate: URL?
        if decoded.hasPrefix("https://") || decoded.hasPrefix("http://") {
            candidate = URL(string: decoded)
        } else if decoded.hasPrefix("/") {
            candidate = URL(string: "https://www.youtube.com\(decoded)")
        } else {
            candidate = nil
        }
        guard let candidate,
              let host = candidate.host?.lowercased(),
              ["youtube.com", "www.youtube.com", "m.youtube.com"].contains(host) else {
            return nil
        }
        return candidate
    }

    static func extractMetaDescription(from html: String) -> String? {
        guard let doc = try? SwiftSoup.parse(html),
              let content = try? doc.select("meta[name=description], meta[property=og:description]").first()?.attr("content") else {
            return nil
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func extractRegexGroup(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }

    static func decodeJSONStringFragment(_ escaped: String) -> String? {
        let wrapped = "\"\(escaped)\""
        return try? JSONDecoder().decode(String.self, from: Data(wrapped.utf8))
    }

    static func buildPlainText(title: String, summary: VideoSummaryResult?, description: String?) -> String {
        var parts = [title]
        if let summary {
            parts.append(summary.summary)
            parts.append(contentsOf: summary.keyTakeaways)
        }
        if let description, !description.isEmpty { parts.append(description) }
        return parts.joined(separator: "\n\n")
    }

    static func buildReaderHTML(_ ctx: YouTubeRenderContext) -> String {
        var sections: [String] = []
        let watchHref = escapeHTML(ctx.target.watchURL.absoluteString)
        let metaText = [ctx.channel, ctx.durationSeconds.map(formatDuration)].compactMap { $0 }.joined(separator: " · ")

        let thumbHTML = ctx.thumbnailURL.map {
            "<img src=\"\(escapeHTML($0.absoluteString))\" alt=\"\(escapeHTML(ctx.title))\" />"
        } ?? ""
        sections.append("""
        <section class="tb-card tb-yt-card">
          \(thumbHTML)
          <div class="tb-yt-meta">
            <span class="tb-embed-badge">▶ YOUTUBE VIDEO\(metaText.isEmpty ? "" : " · \(escapeHTML(metaText.uppercased()))")</span>
            <p class="tb-yt-note">Offline video playback isn't supported for YouTube. Tap below to watch when online.</p>
            <a class="tb-yt-watch-btn" href="\(watchHref)">Watch on YouTube ↗</a>
          </div>
        </section>
        """)

        if let summary = ctx.summary {
            let bullets = summary.keyTakeaways.map { "<li>\(escapeHTML($0))</li>" }.joined()
            sections.append("""
            <section class="tb-card tb-yt-summary">
              <div class="tb-entry-time">✦ ON-DEVICE SUMMARY</div>
              <p>\(escapeHTML(summary.summary))</p>
              \(bullets.isEmpty ? "" : "<ul>\(bullets)</ul>")
            </section>
            """)
        }

        if let description = ctx.description, !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("""
            <section class="tb-card tb-yt-desc">
              <div class="tb-entry-time">VIDEO DESCRIPTION</div>
              \(formatDescriptionHTML(description))
            </section>
            """)
        }

        if ctx.summary == nil, let transcriptExcerpt = ctx.transcriptExcerpt, !transcriptExcerpt.isEmpty {
            sections.append("""
            <section class="tb-card tb-yt-desc">
              <div class="tb-entry-time">TRANSCRIPT EXCERPT</div>
              <p>\(escapeHTML(String(transcriptExcerpt.prefix(1_800))))</p>
            </section>
            """)
        }
        return sections.joined(separator: "\n")
    }

    static func formatDescriptionHTML(_ text: String) -> String {
        let escaped = escapeHTML(text)
        let linked = escaped.replacingOccurrences(
            of: #"(https?://[^\s<]+)"#,
            with: #"<a href="$1">$1</a>"#,
            options: .regularExpression
        )
        return linked
            .components(separatedBy: "\n\n")
            .map { "<p>\($0.replacingOccurrences(of: "\n", with: "<br />"))</p>" }
            .joined()
    }

    static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
