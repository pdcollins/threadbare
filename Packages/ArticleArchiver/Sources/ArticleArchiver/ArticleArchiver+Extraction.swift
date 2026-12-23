import Foundation
import SwiftSoup
import WebKit

extension ArticleArchiver {
    /// Extracts OpenGraph / Twitter hero image URL from raw HTML so Apple News-style lead imagery
    /// is preserved even when Readability strips header hero containers.
    public static func extractHeroImageURL(from html: String, baseURL: URL) -> URL? {
        guard let doc = try? SwiftSoup.parse(html, baseURL.absoluteString) else { return nil }
        let selectors = [
            "meta[property=og:image]",
            "meta[name=twitter:image]",
            "meta[property=og:image:secure_url]"
        ]
        for selector in selectors {
            if let content = try? doc.select(selector).first()?.attr("content"),
               !content.isEmpty,
               let resolved = URL(string: content, relativeTo: baseURL)?.absoluteURL {
                return resolved
            }
        }
        return nil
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
    func extractWithReadability(html: String, baseURL: URL) async throws -> ReadabilityExtraction? {
        let bridge = ReadabilityBridge.shared
        guard bridge.isAvailable else { return nil }
        return try await bridge.extract(html: html, baseURL: baseURL)
    }

    func localizeHTML(
        html: String,
        context: LocalizationContext
    ) async throws -> LocalizedHTMLResult {
        let doc = try SwiftSoup.parse(html, context.baseURL.absoluteString)

        // 1. Resolve full-resolution candidate URLs BEFORE stripping `<picture> <source>` & data attributes
        let imageElements = try doc.select("img").array().prefix(30)
        let resolvedImageURLs: [ObjectIdentifier: [URL]] = Dictionary(
            uniqueKeysWithValues: imageElements.map { img in
                (ObjectIdentifier(img), Self.resolveFullResImageCandidates(for: img, baseURL: context.baseURL))
            }
        )

        // 2. Strip UI chrome, `<picture> <source>`, inline styles, buttons, SVGs, and duplicate titles
        try doc.select("picture source").remove()
        try ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: context.articleTitle)

        // 3. Optional On-Device Apple Intelligence junk-block pruning (never rewrites prose!)
        if context.settings.enableOnDeviceIntelligenceCleaning {
            await ArticleIntelligenceCleaner.pruneJunkBlocks(in: doc)
        }

        // 4. Download highest-resolution available images locally + optional iOS 27 AI image classification
        var totalImageBytes: Int64 = 0
        var downloadedSources = Set<String>()
        var classifiedImageCount = 0

        for (index, img) in imageElements.enumerated() where img.parent() != nil {
            let candidates = resolvedImageURLs[ObjectIdentifier(img)] ?? []
            let downloaded = await processArticleImage(
                img,
                candidates: candidates,
                index: index,
                classifiedCount: &classifiedImageCount,
                context: context
            )
            if let downloaded {
                downloadedSources.insert(downloaded.sourceURL.absoluteString)
                totalImageBytes += downloaded.bytes
            }
        }

        if let heroImageURL = context.heroImageURL,
           !downloadedSources.contains(heroImageURL.absoluteString),
           let hero = await downloadBestImage(
               candidates: [heroImageURL],
               storyID: context.storyID,
               stem: "hero",
               settings: context.settings
           ) {
            try doc.body()?.prepend("<figure class=\"tb-hero\"><img src=\"\(hero.fileURL.lastPathComponent)\" alt=\"\" /></figure>")
            totalImageBytes += hero.bytes
        }

        let bodyHTML = try doc.body()?.html() ?? html
        let plainText = try doc.body()?.text() ?? ""
        return LocalizedHTMLResult(cleanHTML: bodyHTML, plainText: plainText, imageBytes: totalImageBytes)
    }

    private func processArticleImage(
        _ img: Element,
        candidates: [URL],
        index: Int,
        classifiedCount: inout Int,
        context: LocalizationContext
    ) async -> DownloadedImageAsset? {
        guard let asset = await downloadBestImage(
            candidates: candidates,
            storyID: context.storyID,
            stem: "img_\(index)",
            settings: context.settings
        ) else {
            try? img.remove()
            return nil
        }

        if context.settings.enableOnDeviceIntelligenceCleaning,
           context.settings.enableIntelligenceImageFiltering,
           classifiedCount < 8 {
            classifiedCount += 1
            let verdict = await ArticleIntelligenceCleaner.classifyAndDescribeImage(
                at: asset.fileURL,
                existingAlt: try? img.attr("alt")
            )
            if !verdict.keepAsEditorialImage {
                try? FileManager.default.removeItem(at: asset.fileURL)
                try? img.remove()
                return nil
            }
            if let alt = verdict.altText, !alt.isEmpty {
                _ = try? img.attr("alt", alt)
            }
        }

        _ = try? img.attr("src", asset.fileURL.lastPathComponent)
        _ = try? img.removeAttr("srcset")
        _ = try? img.removeAttr("sizes")
        _ = try? img.removeAttr("loading")
        return asset
    }

    private func downloadBestImage(
        candidates: [URL],
        storyID: Int,
        stem: String,
        settings: DownloadSettings
    ) async -> DownloadedImageAsset? {
        for candidate in candidates {
            let req = makeRequest(url: candidate, settings: settings, timeout: 12)
            guard let (imgData, imgResponse) = try? await session.data(for: req),
                  let http = imgResponse as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  ArticleHTMLSanitizer.isValidArticleImage(data: imgData, url: candidate) else {
                continue
            }
            let ext = Self.imageFileExtension(mimeType: imgResponse.mimeType, url: candidate)
            let filename = "\(stem).\(ext)"
            if let fileURL = try? await fileStore.writeFile(imgData, storyID: storyID, filename: filename) {
                return DownloadedImageAsset(sourceURL: candidate, fileURL: fileURL, bytes: Int64(imgData.count))
            }
        }
        return nil
    }

    /// Collects image URLs ordered from highest-resolution full-size candidate down to fallback `src`:
    /// 1. Explicit full-res data attributes (`data-orig-file`, `data-full-url`, `data-large-file`, `data-zoom-src`)
    /// 2. Parent `<a href="...jpg/png/webp">` direct image links
    /// 3. Highest width/density descriptor from `<picture> <source srcset>` and `<img srcset>` / `data-srcset`
    /// 4. Lazy-loading attributes (`data-src`, `data-original`) and standard `src`
    public static func resolveFullResImageCandidates(for img: Element, baseURL: URL) -> [URL] {
        var ordered: [URL] = []

        func appendIfValid(_ raw: String?) {
            guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  !raw.hasPrefix("data:"),
                  let url = URL(string: raw, relativeTo: baseURL)?.absoluteURL,
                  !ordered.contains(url) else { return }
            ordered.append(url)
        }

        // 1. Explicit full-res attributes
        for attr in ["data-orig-file", "data-full-url", "data-large-file", "data-zoom-src", "data-hi-res-src"] {
            appendIfValid(try? img.attr(attr))
        }

        // 2. Parent anchor pointing directly to a full-res image file
        if let parent = img.parent(), parent.tagName().lowercased() == "a",
           let href = try? parent.attr("abs:href"),
           let linkURL = URL(string: href),
           ["jpg", "jpeg", "png", "webp", "heic", "gif"].contains(linkURL.pathExtension.lowercased()) {
            appendIfValid(linkURL.absoluteString)
        }

        // 3. Parse srcset from `<picture> <source>` and `<img>` sorted by highest resolution descriptor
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

        // 4. Lazy-load attributes and standard src fallback
        for attr in ["data-src", "data-lazy-src", "data-original", "data-actualsrc"] {
            appendIfValid(try? img.attr(attr))
        }
        appendIfValid(try? img.attr("abs:src"))
        return ordered
    }

    static func highestResolutionSrcsetURLs(from srcsets: [String], baseURL: URL) -> [URL] {
        var scored: [(score: Double, url: URL)] = []
        for srcset in srcsets {
            for entry in srcset.split(separator: ",") {
                let parts = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(whereSeparator: \.isWhitespace)
                guard let rawURL = parts.first.map(String.init),
                      !rawURL.hasPrefix("data:"),
                      let url = URL(string: rawURL, relativeTo: baseURL)?.absoluteURL else { continue }
                var score: Double = 1.0
                if parts.count >= 2 {
                    let descriptor = String(parts[1]).lowercased()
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
    func captureWebArchive(url: URL, stripTrackers: Bool) async throws -> Data {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        if stripTrackers, let ruleList = await ContentBlockerRules.compileRuleList() {
            config.userContentController.add(ruleList)
        }
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 1200), configuration: config)
        let delegate = NavigationCompletionDelegate()
        webView.navigationDelegate = delegate
        webView.load(URLRequest(url: url))
        try await delegate.waitForLoad(timeoutSeconds: 15)
        return try await withCheckedThrowingContinuation { continuation in
            webView.createWebArchiveData { result in
                continuation.resume(with: result)
            }
        }
    }
}

@MainActor
private final class NavigationCompletionDelegate: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var timeoutTask: Task<Void, Never>?

    func waitForLoad(timeoutSeconds: UInt64) async throws {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            self.timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                guard let self, let pending = self.continuation else { return }
                self.continuation = nil
                pending.resume(throwing: URLError(.timedOut))
            }
        }
    }

    private func finish(with error: Error? = nil) {
        timeoutTask?.cancel()
        timeoutTask = nil
        guard let pending = continuation else { return }
        continuation = nil
        if let error {
            pending.resume(throwing: error)
        } else {
            pending.resume()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(with: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(with: error)
    }
}
