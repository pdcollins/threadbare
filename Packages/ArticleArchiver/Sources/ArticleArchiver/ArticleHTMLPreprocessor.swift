import Foundation
import SwiftSoup

/// Pre-Readability semantic HTML preprocessor that preserves structural boundaries and
/// converts videos & interactive widgets into clean, themed offline placeholder cards
/// before Readability.js strips non-prose elements (`<iframe>`, `<video>`, `<canvas>`).
public enum ArticleHTMLPreprocessor {
    /// CSS classes whitelisted through BOTH `Readability(doc, { classesToPreserve })` and `ArticleHTMLSanitizer`.
    public static let preservedClasses: [String] = [
        "tb-hero", "tb-card", "tb-post-card", "tb-live-entry", "tb-entry-time", "tb-table-wrap",
        "tb-video", "tb-video-slot",
        "tb-embed", "tb-embed-video", "tb-embed-interactive",
        "tb-embed-link", "tb-embed-badge", "tb-embed-title", "tb-embed-sub",
        "tb-tweet-thread", "tb-tweet-connector", "tb-tweet-quote", "tb-tweet-stats",
        "tb-chat-thread", "tb-chat-turn", "tb-chat-human", "tb-chat-assistant",
        "tb-chat-header", "tb-chat-role", "tb-chat-body", "tb-chat-thinking",
        "tb-yt-card", "tb-yt-meta", "tb-yt-note", "tb-yt-watch-btn", "tb-yt-summary", "tb-yt-desc"
    ] + TweetCardFormatter.preservedClasses

    private static let ignoredIframeSubstrings = [
        "doubleclick", "googlesyndication", "adservice", "adnxs", "taboola", "outbrain",
        "recaptcha", "hcaptcha", "turnstile", "challenges.cloudflare",
        "facebook.com/plugins", "platform.twitter.com/widgets/widget_iframe",
        "analytics", "googletagmanager", "pixel", "beacon", "consent", "cookie", "onetrust"
    ]

    private static let videoHosts = [
        "youtube.com", "youtube-nocookie.com", "youtu.be",
        "vimeo.com", "player.vimeo.com", "dailymotion.com",
        "loom.com", "wistia.net", "twitch.tv", "streamable.com", "jwplayer.com"
    ]

    private static let cardClassKeywords = [
        "card", "panel", "tile", "live-post", "live-update", "liveblog",
        "blog-entry", "timeline-item", "update-item", "feature-box", "grid-item"
    ]

    private static let excludedContainerKeywords = [
        "nav", "menu", "footer", "header", "sidebar", "related", "share",
        "social-bar", "newsletter", "subscribe", "cookie", "modal", "popup", "comment", "promo", "ad-"
    ]

    private static let nonArticlePreStripSelectors: [String] = [
        "article[class*=teaser]", "[id*=sidebar]", "[role=complementary]"
    ]

    private static let nonArticlePreStripTokens: [String] = [
        "related-content", "related-articles", "related-posts", "related-stories",
        "related-updates", "related-issues", "pane-blog-related", "teaser-feed", "sidebar"
    ]

    /// Prepares raw HTML prior to `Readability.js` extraction so videos, interactive widgets
    /// (like Mistral's Magnonatlas), embedded tweets, and bounded cards/sections survive cleanly.
    public static func prepareForReadability(
        html: String,
        baseURL: URL,
        preserveDirectVideos: Bool = false
    ) -> String {
        guard let doc = try? SwiftSoup.parse(html, baseURL.absoluteString) else { return html }
        normalizeCustomArticleElements(in: doc)
        for selector in nonArticlePreStripSelectors {
            _ = try? doc.select(selector).remove()
        }
        ArticleHTMLSanitizer.removeChromeByClassTokens(in: doc, keywords: nonArticlePreStripTokens)
        replaceMediaAndInteractiveElements(in: doc, baseURL: baseURL, preserveDirectVideos: preserveDirectVideos)
        preserveTableIconSemantics(in: doc)
        tagEmbeddedSocialPosts(in: doc)
        tagBoundedSectionCards(in: doc)
        separateAdjacentTimeElements(in: doc)
        return (try? doc.html()) ?? html
    }

    /// Normalizes custom WebComponent article tags (such as Distill.pub's `<d-article>`, `<d-figure>`)
    /// into standard semantic HTML so Readability.js extracts them cleanly instead of discarding them.
    private static func normalizeCustomArticleElements(in doc: Document) {
        _ = try? doc.select("d-front-matter, d-appendix, d-hover-box, d-footnote-list, d-citation-list, d-bibliography").remove()
        if let dArticles = try? doc.select("d-article").array() {
            for element in dArticles {
                _ = try? element.tagName("article")
            }
        }
        if let dFigures = try? doc.select("d-figure").array() {
            for element in dFigures {
                _ = try? element.tagName("figure")
            }
        }
    }

    private static func replaceMediaAndInteractiveElements(
        in doc: Document,
        baseURL: URL,
        preserveDirectVideos: Bool
    ) {
        let iframes = (try? doc.select("iframe").array()) ?? []
        for iframe in iframes {
            replaceIframeWithPlaceholder(iframe, baseURL: baseURL)
        }

        let videos = (try? doc.select("video").array()) ?? []
        for video in videos {
            replaceVideoWithPlaceholder(video, baseURL: baseURL, preserveDirectVideo: preserveDirectVideos)
        }

        let canvases = (try? doc.select("canvas").array()) ?? []
        for canvas in canvases {
            replaceInteractiveCanvasWithPlaceholder(canvas, baseURL: baseURL)
        }
    }

    private static func replaceIframeWithPlaceholder(_ iframe: Element, baseURL: URL) {
        let rawSrc = ((try? iframe.attr("src")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedURL = URL(string: rawSrc, relativeTo: baseURL)?.absoluteURL
        let lowerSrc = (resolvedURL?.absoluteString ?? rawSrc).lowercased()

        if isTinyOrHidden(iframe) || ignoredIframeSubstrings.contains(where: { lowerSrc.contains($0) }) {
            try? iframe.remove()
            return
        }

        let host = resolvedURL?.host?.lowercased() ?? ""
        let isVideo = videoHosts.contains(where: { host.contains($0) })
        let title = bestLabel(for: iframe, fallbackURL: resolvedURL, defaultLabel: isVideo ? "Embedded Video" : "Interactive Content")
        let targetURL = normalizedExternalLink(from: resolvedURL, fallback: baseURL)

        let cardHTML: String
        if isVideo {
            let provider = videoProviderName(for: host)
            cardHTML = makeEmbedCardHTML(
                kindClass: "tb-embed-video",
                badge: "▶ VIDEO · \(provider)",
                title: title,
                subtitle: "Tap to watch online when connected",
                href: targetURL.absoluteString
            )
        } else {
            let domainSuffix = host.isEmpty ? "" : " · \(host.replacingOccurrences(of: "www.", with: ""))"
            cardHTML = makeEmbedCardHTML(
                kindClass: "tb-embed-interactive",
                badge: "✦ INTERACTIVE\(domainSuffix.uppercased())",
                title: title,
                subtitle: "Interactive media unavailable offline · Open online",
                href: targetURL.absoluteString
            )
        }
        replaceElement(iframe, withHTML: cardHTML)
    }

    private static func replaceInteractiveCanvasWithPlaceholder(_ canvas: Element, baseURL: URL) {
        if isTinyOrHidden(canvas) {
            try? canvas.remove()
            return
        }
        let label = bestLabel(for: canvas, fallbackURL: nil, defaultLabel: "")
        guard !label.isEmpty else {
            try? canvas.remove()
            return
        }
        let cardHTML = makeEmbedCardHTML(
            kindClass: "tb-embed-interactive",
            badge: "✦ INTERACTIVE VISUALIZATION",
            title: label,
            subtitle: "Interactive canvas unavailable offline · Open online",
            href: baseURL.absoluteString
        )
        replaceElement(canvas, withHTML: cardHTML)
    }

    private static func tagEmbeddedSocialPosts(in doc: Document) {
        TweetCardFormatter.formatEmbeddedTweets(in: doc)
        let selectors = ["[class*=bsky-embed]", "[class*=mastodon-embed]"]
        for selector in selectors {
            let matches = (try? doc.select(selector).array()) ?? []
            for element in matches {
                _ = try? element.addClass("tb-card")
                _ = try? element.addClass("tb-post-card")
            }
        }
    }

    private static func tagBoundedSectionCards(in doc: Document) {
        guard let body = doc.body() else { return }
        let candidates = (try? body.select("section, article, div").array()) ?? []
        var parentCounts: [ObjectIdentifier: [Element]] = [:]

        for element in candidates {
            guard let parent = element.parent() else { continue }
            let tag = element.tagName().lowercased()
            let classAndID = (((try? element.className()) ?? "") + " " + element.id()).lowercased()
            if excludedContainerKeywords.contains(where: { classAndID.contains($0) }) { continue }
            if classAndID.contains("tb-embed") || classAndID.contains("tb-post-card") || classAndID.contains("tb-tweet") { continue }

            let isCardLike = tag == "article"
                || tag == "section"
                || cardClassKeywords.contains(where: { classAndID.contains($0) })
            guard isCardLike else { continue }

            // Avoid tagging wrapper containers that themselves hold multiple nested sections/articles
            let nestedSections = ((try? element.select("> section, > article").size()) ?? 0)
            guard nestedSections == 0 else { continue }
            let textLen = ((try? element.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).count
            guard textLen >= 40, textLen <= 2_800 else { continue }
            parentCounts[ObjectIdentifier(parent), default: []].append(element)
        }

        for siblings in parentCounts.values where siblings.count >= 2 && siblings.count <= 40 {
            for sibling in siblings {
                _ = try? sibling.addClass("tb-card")
            }
        }
    }

    private static func separateAdjacentTimeElements(in doc: Document) {
        let times = (try? doc.select("time").array()) ?? []
        for timeEl in times {
            if let nextSibling = try? timeEl.nextElementSibling(),
               ["span", "time", "div"].contains(nextSibling.tagName().lowercased()) {
                _ = try? timeEl.after(" ")
            }
        }
    }

    /// Replaces checkmark/cross `<svg>` icons inside comparison table cells with `✓` / `—` before `<svg>` removal.
    private static func preserveTableIconSemantics(in doc: Document) {
        let cells = (try? doc.select("td, th").array()) ?? []
        for cell in cells {
            let text = ((try? cell.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.isEmpty else { continue }
            guard let svg = try? cell.select("svg").first() else { continue }
            let raw = (
                ((try? svg.className()) ?? "") + " " +
                ((try? svg.attr("aria-label")) ?? "") + " " +
                ((try? svg.select("title").text()) ?? "") + " " +
                ((try? cell.attr("aria-label")) ?? "")
            ).lowercased()
            if raw.contains("check") || raw.contains("tick") || raw.contains("yes") || raw.contains("included") {
                _ = try? svg.after("✓")
                try? svg.remove()
            } else if raw.contains("cross") || raw.contains("close") || raw.contains("minus") || raw.contains("x-mark") {
                _ = try? svg.after("—")
                try? svg.remove()
            }
        }
    }
}

public extension ArticleHTMLPreprocessor {
    static func extractDirectVideoSourceURL(from video: Element, baseURL: URL) -> URL? {
        let directSrc = ((try? video.attr("src")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sources = ((try? video.select("source[src]").array()) ?? []).compactMap { source -> (URL, String)? in
            let raw = ((try? source.attr("src")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty, let url = URL(string: raw, relativeTo: baseURL)?.absoluteURL else { return nil }
            return (url, ((try? source.attr("type")) ?? "").lowercased())
        }
        if let mp4 = sources.first(where: { $0.1.contains("mp4") || ["mp4", "m4v", "mov"].contains($0.0.pathExtension.lowercased()) }) {
            return mp4.0
        }
        if !directSrc.isEmpty, let url = URL(string: directSrc, relativeTo: baseURL)?.absoluteURL,
           ["mp4", "m4v", "mov", "webm"].contains(url.pathExtension.lowercased()) {
            return url
        }
        return sources.first(where: { ["mp4", "m4v", "mov", "webm"].contains($0.0.pathExtension.lowercased()) || $0.1.hasPrefix("video/") })?.0
    }
}

private extension ArticleHTMLPreprocessor {
    static func replaceVideoWithPlaceholder(_ video: Element, baseURL: URL, preserveDirectVideo: Bool) {
        guard !isTinyOrHidden(video) else { try? video.remove(); return }
        let directVideoURL = extractDirectVideoSourceURL(from: video, baseURL: baseURL)
        let directSrc = (try? video.attr("src")) ?? ""
        let sourceSrc = (try? video.select("source[src]").first()?.attr("src")) ?? ""
        let candidateURL = directVideoURL ?? URL(string: !directSrc.isEmpty ? directSrc : sourceSrc, relativeTo: baseURL)?.absoluteURL
        let resolvedURL = safeHTTPURL(candidateURL) ?? baseURL
        let title = bestLabel(for: video, fallbackURL: resolvedURL, defaultLabel: "Embedded Video")
        if preserveDirectVideo, let directVideoURL, let safeDirectVideo = safeHTTPURL(directVideoURL) {
            let rawPoster = ((try? video.attr("poster")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedPoster = rawPoster.isEmpty ? nil : URL(string: rawPoster, relativeTo: baseURL)?.absoluteURL
            let poster = safeHTTPURL(resolvedPoster)?.absoluteString ?? ""
            let slotHTML = """
            <figure class="tb-embed tb-embed-video tb-video-slot">
              <a class="tb-embed-link" href="\(escapeHTML(safeDirectVideo.absoluteString))" title="\(escapeHTML(poster))">
                <span class="tb-embed-badge">▶ VIDEO</span><p class="tb-embed-title">\(escapeHTML(title))</p>
                <span class="tb-embed-sub">Tap to watch online when connected</span>
              </a>
            </figure>
            """
            replaceElement(video, withHTML: slotHTML)
            return
        }
        replaceElement(video, withHTML: makeEmbedCardHTML(
            kindClass: "tb-embed-video", badge: "▶ VIDEO", title: title,
            subtitle: "Tap to watch online when connected", href: resolvedURL.absoluteString
        ))
    }
    static func bestLabel(for element: Element, fallbackURL: URL?, defaultLabel: String) -> String {
        for attr in ["title", "aria-label", "data-title", "alt", "name"] {
            let value = ((try? element.attr(attr)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if value.count >= 3 && value.count <= 140 { return value }
        }
        if let parent = element.parent() {
            if let caption = try? parent.select("figcaption").first()?.text(),
               caption.trimmingCharacters(in: .whitespacesAndNewlines).count >= 3 {
                return String(caption.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
            }
            for attr in ["aria-label", "data-title", "data-component", "id"] {
                let value = ((try? parent.attr(attr)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let readable = humanizeIdentifier(value) { return readable }
            }
        }
        if let readableID = humanizeIdentifier(element.id()) { return readableID }
        if let pathTitle = fallbackURL?.lastPathComponent, pathTitle.count >= 4, pathTitle.count <= 60,
           !["embed", "watch", "index.html", "player"].contains(pathTitle.lowercased()) {
            return pathTitle.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").capitalized
        }
        return defaultLabel
    }

    static func humanizeIdentifier(_ raw: String) -> String? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 4, cleaned.count <= 60 else { return nil }
        let lower = cleaned.lowercased()
        let generic = ["canvas", "embed", "wrapper", "container", "widget", "chart", "root", "app", "iframe"]
        guard !generic.contains(lower), !lower.hasPrefix("ember"), !lower.hasPrefix("react") else { return nil }
        let words = cleaned.replacingOccurrences(of: "[-_]+", with: " ", options: .regularExpression)
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    static func safeHTTPURL(_ url: URL?) -> URL? {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    static func normalizedExternalLink(from url: URL?, fallback: URL) -> URL {
        guard let url = safeHTTPURL(url) else { return fallback }
        let host = url.host?.lowercased() ?? ""
        if host.contains("youtube.com") || host.contains("youtube-nocookie.com"),
           url.path.hasPrefix("/embed/") {
            let videoID = url.lastPathComponent
            if let watchURL = URL(string: "https://www.youtube.com/watch?v=\(videoID)") {
                return watchURL
            }
        }
        return url
    }

    static func videoProviderName(for host: String) -> String {
        if host.contains("youtu") { return "YOUTUBE" }
        if host.contains("vimeo") { return "VIMEO" }
        if host.contains("loom") { return "LOOM" }
        if host.contains("twitch") { return "TWITCH" }
        return "MEDIA"
    }

    static func isTinyOrHidden(_ element: Element) -> Bool {
        let width = Int((try? element.attr("width")) ?? "")
        let height = Int((try? element.attr("height")) ?? "")
        if let width, width > 0, width < 90 { return true }
        if let height, height > 0, height < 60 { return true }
        let style = ((try? element.attr("style")) ?? "").lowercased()
        return style.contains("display:none") || style.contains("display: none") || style.contains("visibility:hidden")
    }

    static func makeEmbedCardHTML(
        kindClass: String,
        badge: String,
        title: String,
        subtitle: String,
        href: String
    ) -> String {
        let safeBadge = escapeHTML(badge)
        let safeTitle = escapeHTML(title)
        let safeSub = escapeHTML(subtitle)
        let safeHref = escapeHTML(href)
        return """
        <figure class="tb-embed \(kindClass)">
          <a class="tb-embed-link" href="\(safeHref)">
            <span class="tb-embed-badge">\(safeBadge)</span>
            <p class="tb-embed-title">\(safeTitle)</p>
            <span class="tb-embed-sub">\(safeSub)</span>
          </a>
        </figure>
        """
    }

    static func replaceElement(_ element: Element, withHTML html: String) {
        _ = try? element.after(html)
        try? element.remove()
    }

    static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
