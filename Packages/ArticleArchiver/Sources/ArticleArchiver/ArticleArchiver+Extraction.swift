import CryptoKit
import Foundation
import HNCore
import SwiftSoup
import WebKit

struct StructuredArchivePayload: Sendable {
    let title: String
    let byline: String?
    let excerpt: String?
    let html: String
    let plainText: String
    let baseURL: URL
}

extension ArticleArchiver {
    /// Resolves first-class specialized sources (GitHub README, shared AI chats, X/Bluesky posts, YouTube)
    /// in one shared helper used by both direct archiving and two-phase offline staging.
    func resolveSpecializedPayload(
        url: URL,
        fallbackTitle: String,
        settings: DownloadSettings
    ) async -> StructuredArchivePayload? {
        if let repoTarget = GitHubReadmeArchiver.parseRepositoryTarget(from: url),
           let readme = await GitHubReadmeArchiver.fetchReadmePayload(for: repoTarget, session: session, settings: settings) {
            return StructuredArchivePayload(
                title: readme.title, byline: readme.byline, excerpt: readme.excerpt,
                html: readme.html, plainText: readme.title, baseURL: readme.baseURL
            )
        }
        if let chatTarget = SharedChatArchiver.parseTarget(from: url),
           let chat = await SharedChatArchiver.fetchPayload(for: chatTarget, fallbackTitle: fallbackTitle, session: session, settings: settings) {
            return StructuredArchivePayload(
                title: chat.title, byline: chat.byline, excerpt: chat.excerpt,
                html: chat.html, plainText: chat.plainText, baseURL: chat.baseURL
            )
        }
        if let socialTarget = SocialPostArchiver.parseTarget(from: url),
           let social = await SocialPostArchiver.fetchPayload(for: socialTarget, fallbackTitle: fallbackTitle, session: session, settings: settings) {
            return StructuredArchivePayload(
                title: social.title, byline: social.byline, excerpt: social.excerpt,
                html: social.html, plainText: social.plainText, baseURL: social.baseURL
            )
        }
        if let ytTarget = YouTubeArchiver.parseTarget(from: url),
           let video = await YouTubeArchiver.fetchPayload(for: ytTarget, fallbackTitle: fallbackTitle, session: session, settings: settings) {
            return StructuredArchivePayload(
                title: video.title, byline: video.byline, excerpt: video.excerpt,
                html: video.html, plainText: video.plainText, baseURL: video.baseURL
            )
        }
        return nil
    }

    /// Extracts OpenGraph / Twitter hero image URL from an already-parsed document.
    public static func extractHeroImageURL(from doc: Document, baseURL: URL) -> URL? {
        for selector in ["meta[property=og:image]", "meta[name=twitter:image]", "meta[property=og:image:secure_url]"] {
            if let content = try? doc.select(selector).first()?.attr("content"),
               !content.isEmpty,
               let resolved = URL(string: content, relativeTo: baseURL)?.absoluteURL {
                return resolved
            }
        }
        return nil
    }

    /// Extracts OpenGraph / Twitter hero image URL from raw HTML so Apple News-style lead imagery
    /// is preserved even when Readability strips header hero containers.
    public static func extractHeroImageURL(from html: String, baseURL: URL) -> URL? {
        guard let doc = try? SwiftSoup.parse(html, baseURL.absoluteString) else { return nil }
        return extractHeroImageURL(from: doc, baseURL: baseURL)
    }

    /// Detects common anti-bot / Cloudflare / Turnstile interstitial pages so we mark them
    /// `commentsOnlyPaywalled` cleanly rather than archiving a challenge page.
    public static func looksLikeAntiBotChallenge(_ html: String) -> Bool {
        let lower = html.lowercased()
        let markers = [
            "cf-browser-verification",
            "challenges.cloudflare.com",
            "just a moment...",
            "enable javascript and cookies to continue",
            "checking if the site connection is secure",
            "attention required! | cloudflare"
        ]
        return html.count < 25_000 && markers.contains { lower.contains($0) }
    }

    public static func imageFileExtension(mimeType: String?, url: URL) -> String {
        switch mimeType?.lowercased() {
        case "image/png": return "png"
        case "image/webp": return "webp"
        case "image/gif": return "gif"
        case "image/svg+xml": return "svg"
        case "image/avif": return "avif"
        case "image/heic": return "heic"
        case "image/jpeg", "image/jpg": return "jpg"
        default:
            let ext = url.pathExtension.lowercased()
            let allowed: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "svg", "avif", "heic"]
            return allowed.contains(ext) ? ext : "jpg"
        }
    }

    @MainActor
    func extractWithReadability(
        html: String,
        baseURL: URL,
        preserveDirectVideos: Bool = false
    ) async throws -> ReadabilityExtraction? {
        let bridge = ReadabilityBridge.shared
        guard bridge.isAvailable else { return nil }
        return try await bridge.extract(html: html, baseURL: baseURL, preserveDirectVideos: preserveDirectVideos)
    }

    func localizeHTML(
        html: String,
        context: LocalizationContext
    ) async throws -> LocalizedHTMLResult {
        let doc = try SwiftSoup.parse(html, context.baseURL.absoluteString)
        let imageElements = Array(try doc.select("img").array().prefix(60))
        let resolvedImageURLs: [ObjectIdentifier: [URL]] = Dictionary(
            uniqueKeysWithValues: imageElements.map { img in
                (ObjectIdentifier(img), Self.resolveFullResImageCandidates(for: img, baseURL: context.baseURL))
            }
        )

        // Strip repeated author-avatar URLs (any image key appearing 3+ times is a live-blog avatar/badge)
        let repeatedAvatarKeys = Self.detectRepeatedImageKeys(in: imageElements, resolved: resolvedImageURLs)
        for img in imageElements {
            if let firstURL = resolvedImageURLs[ObjectIdentifier(img)]?.first,
               repeatedAvatarKeys.contains(Self.canonicalImageKey(for: firstURL)) {
                try? img.remove()
            }
        }

        try doc.select("picture source").remove()
        Self.resolveRelativeAnchors(in: doc, baseURL: context.baseURL)
        try ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: context.articleTitle)
        if context.settings.enableOnDeviceIntelligenceCleaning {
            await ArticleIntelligenceCleaner.pruneJunkBlocks(in: doc)
        }

        // Re-query attached `<img>` elements after sanitization/pruning so detached subtrees are never processed.
        let attachedImages = Array((try? doc.select("img").array().prefix(60)) ?? [])
        var state = ImageLocalizationState()
        for (index, img) in attachedImages.enumerated() {
            let candidates = resolvedImageURLs[ObjectIdentifier(img)]
                ?? Self.resolveFullResImageCandidates(for: img, baseURL: context.baseURL)
            if let primary = candidates.first, !state.seenAssetKeys.insert(Self.canonicalImageKey(for: primary)).inserted {
                try? img.remove()
                continue
            }
            await processArticleImage(img, candidates: candidates, index: index, state: &state, context: context)
        }
        state.totalBytes += await localizeVideoSlotsInPlace(in: doc, storyID: context.storyID, settings: context.settings)
        try await prependHeroIfNeeded(in: doc, state: &state, context: context)

        let bodyHTML = try doc.body()?.html() ?? html
        let plainText = try doc.body()?.text() ?? ""
        return LocalizedHTMLResult(cleanHTML: bodyHTML, plainText: plainText, imageBytes: state.totalBytes)
    }

    private func prependHeroIfNeeded(
        in doc: Document,
        state: inout ImageLocalizationState,
        context: LocalizationContext
    ) async throws {
        guard let heroImageURL = context.heroImageURL,
              !state.seenAssetKeys.contains(Self.canonicalImageKey(for: heroImageURL)),
              let hero = await downloadBestImage(
                  candidates: [heroImageURL],
                  storyID: context.storyID,
                  stem: "hero",
                  settings: context.settings
              ),
              state.seenContentHashes.insert(hero.contentHash).inserted else { return }
        try doc.body()?.prepend("<figure class=\"tb-hero\"><img src=\"\(hero.fileURL.lastPathComponent)\" alt=\"\" /></figure>")
        state.totalBytes += hero.bytes
    }

    private func processArticleImage(
        _ img: Element,
        candidates: [URL],
        index: Int,
        state: inout ImageLocalizationState,
        context: LocalizationContext
    ) async {
        guard let asset = await downloadBestImage(
            candidates: candidates,
            storyID: context.storyID,
            stem: "img_\(index)",
            settings: context.settings
        ) else {
            try? img.remove()
            return
        }

        guard state.seenContentHashes.insert(asset.contentHash).inserted else {
            try? FileManager.default.removeItem(at: asset.fileURL)
            try? img.remove()
            return
        }

        if context.settings.enableOnDeviceIntelligenceCleaning, context.settings.enableIntelligenceImageFiltering, state.classifiedCount < 8 {
            let existingAlt = try? img.attr("alt")
            if ArticleIntelligenceCleaner.shouldClassifyImageWithModel(
                at: asset.fileURL, existingAlt: existingAlt, hasCaption: Self.imageHasCaption(img)
            ) {
                state.classifiedCount += 1
                let verdict = await ArticleIntelligenceCleaner.classifyAndDescribeImage(at: asset.fileURL, existingAlt: existingAlt)
                if !verdict.keepAsEditorialImage {
                    try? FileManager.default.removeItem(at: asset.fileURL); try? img.remove(); return
                }
                if let alt = verdict.altText, !alt.isEmpty { _ = try? img.attr("alt", alt) }
            }
        }

        _ = try? img.attr("src", asset.fileURL.lastPathComponent)
        _ = try? img.removeAttr("srcset")
        _ = try? img.removeAttr("sizes")
        _ = try? img.removeAttr("loading")
        state.seenAssetKeys.insert(Self.canonicalImageKey(for: asset.sourceURL))
        state.totalBytes += asset.bytes
    }

    func downloadBestImage(
        candidates: [URL],
        storyID: Int,
        stem: String,
        settings: DownloadSettings
    ) async -> DownloadedImageAsset? {
        for rawCandidate in candidates {
            guard !Task.isCancelled,
                  let scheme = rawCandidate.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                continue
            }
            let candidate = URLSanitizer.sanitize(rawCandidate)
            guard let fetch = try? await fetchDataWithHTTPSUpgrade(
                url: candidate,
                settings: settings,
                timeout: 12,
                maxBytes: 18_000_000
            ),
                  let http = fetch.response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  ArticleHTMLSanitizer.isValidArticleImage(data: fetch.data, url: fetch.resolvedURL) else {
                continue
            }
            let ext = Self.imageFileExtension(mimeType: fetch.response.mimeType, url: fetch.resolvedURL)
            let filename = "\(stem).\(ext)"
            let digest = SHA256.hash(data: fetch.data).compactMap { String(format: "%02x", $0) }.joined()
            if let fileURL = try? await fileStore.writeFile(fetch.data, storyID: storyID, filename: filename) {
                return DownloadedImageAsset(sourceURL: candidate, fileURL: fileURL, bytes: Int64(fetch.data.count), contentHash: digest)
            }
        }
        return nil
    }

    /// Normalizes CDN resize variants (like FutureCDN `.../w:1200/PJHM7BPs.png.webp` vs `.../PJHM7BPs.png`)
    /// to a single canonical asset key so duplicate hero/inline photos and repeated author avatars are detected reliably.
    public static func canonicalImageKey(for url: URL) -> String {
        let host = url.host?.lowercased() ?? ""
        var stem = url.lastPathComponent.lowercased()
        for suffix in [".webp", ".avif", ".jpg", ".jpeg", ".png", ".gif", ".heic"] where stem.hasSuffix(suffix) {
            stem = String(stem.dropLast(suffix.count))
        }
        return "\(host)/\(stem)"
    }

    static func detectRepeatedImageKeys(
        in images: [Element],
        resolved: [ObjectIdentifier: [URL]]
    ) -> Set<String> {
        var counts: [String: Int] = [:]
        for img in images {
            guard let url = resolved[ObjectIdentifier(img)]?.first else { continue }
            counts[canonicalImageKey(for: url), default: 0] += 1
        }
        // Any image repeated 3+ times in one article is a live-blog reporter avatar or UI badge
        return Set(counts.filter { $0.value >= 3 }.keys)
    }

    /// Collects image URLs ordered from highest-resolution full-size candidate down to fallback `src`.
    public static func resolveFullResImageCandidates(for img: Element, baseURL: URL) -> [URL] {
        var ordered: [URL] = []

        func appendIfValid(_ raw: String?) {
            guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  !raw.hasPrefix("data:"),
                  let url = URL(string: raw, relativeTo: baseURL)?.absoluteURL,
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  !ordered.contains(url) else { return }
            ordered.append(url)
        }

        for attr in ["data-orig-file", "data-full-url", "data-large-file", "data-zoom-src", "data-hi-res-src"] {
            appendIfValid(try? img.attr(attr))
        }

        if let parent = img.parent(), parent.tagName().lowercased() == "a",
           let href = try? parent.attr("abs:href"),
           let linkURL = URL(string: href),
           ["jpg", "jpeg", "png", "webp", "heic", "gif"].contains(linkURL.pathExtension.lowercased()) {
            appendIfValid(linkURL.absoluteString)
        }

        var srcsetStrings: [String] = []
        if let picture = img.parent(), picture.tagName().lowercased() == "picture",
           let sources = try? picture.select("source[srcset]") {
            for source in sources.array() {
                if let val = try? source.attr("srcset"), !val.isEmpty {
                    srcsetStrings.append(val)
                }
            }
        }
        for attr in ["srcset", "data-srcset"] {
            if let val = try? img.attr(attr), !val.isEmpty {
                srcsetStrings.append(val)
            }
        }
        for bestURL in highestResolutionSrcsetURLs(from: srcsetStrings, baseURL: baseURL) {
            appendIfValid(bestURL.absoluteString)
        }

        for attr in ["data-src", "data-lazy-src", "data-original", "data-actualsrc"] {
            appendIfValid(try? img.attr(attr))
        }
        appendIfValid(try? img.attr("abs:src"))
        return ordered
    }

    private static let srcsetEntryRegex = try? NSRegularExpression(
        pattern: #"(\S+?)(?:\s+(\d+(?:\.\d+)?[wx])(?=\s*,|\s*$)|(?=\s*,\s*(?:https?://|/|//)|\s*$))"#,
        options: .caseInsensitive
    )

    /// Parses HTML5 `srcset` safely even when URLs contain commas (e.g., FutureCDN `t:0,l:0,cw:1920,w:1200/...`,
    /// Cloudflare `/cdn-cgi/image/width=1200,quality=80/...`, Cloudinary, or Substack transforms) as well as relative paths.
    public static func highestResolutionSrcsetURLs(from srcsets: [String], baseURL: URL) -> [URL] {
        guard let regex = srcsetEntryRegex else { return [] }

        var scored: [(score: Double, url: URL)] = []
        for srcset in srcsets {
            let trimmed = srcset.trimmingCharacters(in: .whitespacesAndNewlines)
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            for match in regex.matches(in: trimmed, range: range) {
                guard let urlRange = Range(match.range(at: 1), in: trimmed) else { continue }
                let rawURL = String(trimmed[urlRange]).trimmingCharacters(in: CharacterSet(charactersIn: ","))
                guard !rawURL.isEmpty,
                      !rawURL.hasPrefix("data:"),
                      let url = URL(string: rawURL, relativeTo: baseURL)?.absoluteURL,
                      let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" else { continue }

                var score: Double = 1.0
                if match.numberOfRanges > 2,
                   let descRange = Range(match.range(at: 2), in: trimmed) {
                    let descriptor = String(trimmed[descRange]).lowercased()
                    if descriptor.hasSuffix("w"), let width = Double(descriptor.dropLast()) {
                        score = width
                    } else if descriptor.hasSuffix("x"), let dpr = Double(descriptor.dropLast()) {
                        score = dpr * 1_000.0
                    }
                }
                scored.append((score, url))
            }
        }
        return scored.sorted { $0.score > $1.score }.map(\.url)
    }

    @MainActor
    func captureWebArchive(
        url: URL,
        stripTrackers: Bool,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsConstrainedNetworkAccess: Bool = true
    ) async throws -> Data {
        try await WebArchiveCaptureHost.shared.capture(
            url: url,
            stripTrackers: stripTrackers,
            allowsExpensiveNetworkAccess: allowsExpensiveNetworkAccess,
            allowsConstrainedNetworkAccess: allowsConstrainedNetworkAccess
        )
    }
}

private struct ImageLocalizationState {
    var totalBytes: Int64 = 0
    var seenAssetKeys: Set<String> = []
    var seenContentHashes: Set<String> = []
    var classifiedCount: Int = 0
}
