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
        // Remove all non-article UI chrome, buttons, inline SVGs, inline styles, and duplicate titles
        try ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: context.articleTitle)

        var totalImageBytes: Int64 = 0
        var downloadedSources = Set<String>()
        let images = try doc.select("img")

        for (index, img) in images.array().prefix(30).enumerated() {
            guard let resolvedURL = Self.resolveBestImageURL(for: img, baseURL: context.baseURL) else {
                try? img.remove()
                continue
            }
            downloadedSources.insert(resolvedURL.absoluteString)
            if let (filename, bytes) = await downloadLocalImage(
                from: resolvedURL,
                storyID: context.storyID,
                stem: "img_\(index)",
                settings: context.settings
            ) {
                try img.attr("src", filename)
                try img.removeAttr("srcset")
                try img.removeAttr("sizes")
                try img.removeAttr("loading")
                totalImageBytes += bytes
            } else {
                // Remove failed/tiny/icon images so Reader Mode never shows broken placeholders
                try? img.remove()
            }
        }

        if let heroImageURL = context.heroImageURL,
           !downloadedSources.contains(heroImageURL.absoluteString),
           let (heroFile, heroBytes) = await downloadLocalImage(
               from: heroImageURL,
               storyID: context.storyID,
               stem: "hero",
               settings: context.settings
           ) {
            try doc.body()?.prepend("<figure class=\"tb-hero\"><img src=\"\(heroFile)\" alt=\"\" /></figure>")
            totalImageBytes += heroBytes
        }

        let bodyHTML = try doc.body()?.html() ?? html
        let plainText = try doc.body()?.text() ?? ""
        return LocalizedHTMLResult(cleanHTML: bodyHTML, plainText: plainText, imageBytes: totalImageBytes)
    }

    private func downloadLocalImage(
        from imgURL: URL,
        storyID: Int,
        stem: String,
        settings: DownloadSettings
    ) async -> (filename: String, bytes: Int64)? {
        let req = makeRequest(url: imgURL, settings: settings, timeout: 10)
        guard let (imgData, imgResponse) = try? await session.data(for: req),
              let http = imgResponse as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              ArticleHTMLSanitizer.isValidArticleImage(data: imgData, url: imgURL) else {
            return nil
        }
        let ext = Self.imageFileExtension(mimeType: imgResponse.mimeType, url: imgURL)
        let filename = "\(stem).\(ext)"
        guard (try? await fileStore.writeFile(imgData, storyID: storyID, filename: filename)) != nil else {
            return nil
        }
        return (filename, Int64(imgData.count))
    }

    /// Resolves real image URLs from standard `src`, lazy-loading `data-src`/`data-original`, or `srcset`.
    private static func resolveBestImageURL(for img: Element, baseURL: URL) -> URL? {
        let lazyAttrs = ["data-src", "data-lazy-src", "data-original", "data-actualsrc"]
        for attr in lazyAttrs {
            if let raw = try? img.attr(attr), !raw.isEmpty, !raw.hasPrefix("data:"),
               let url = URL(string: raw, relativeTo: baseURL)?.absoluteURL {
                return url
            }
        }
        if let srcset = try? img.attr("srcset"), !srcset.isEmpty {
            let candidates = srcset.split(separator: ",").compactMap { entry -> String? in
                entry.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init)
            }
            if let best = candidates.last, !best.hasPrefix("data:"),
               let url = URL(string: best, relativeTo: baseURL)?.absoluteURL {
                return url
            }
        }
        if let src = try? img.attr("abs:src"), !src.isEmpty, !src.hasPrefix("data:"),
           let url = URL(string: src) {
            return url
        }
        return nil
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
