import Foundation
import HNCore
import OfflineStorage
import PDFKit
import SwiftSoup
import WebKit

private struct LocalizedHTMLResult: Sendable {
    let cleanHTML: String
    let plainText: String
    let imageBytes: Int64
}

/// Orchestrates full-page offline archiving:
/// 1. PDF links -> HEAD size preflight + streamed to disk with PDFKit text extraction for FTS5.
/// 2. Standard HTML -> bundled Readability.js via `ReadabilityBridge` -> `SwiftSoup` cleanup + local image caching.
/// 3. Full WebArchive mode (or JS-heavy SPA fallback) -> offscreen `WKWebView.createWebArchiveData()` with tracker blocking.
/// 4. Paywalls & anti-bot challenges -> gracefully marked `commentsOnlyPaywalled` while preserving comments.
public actor ArticleArchiver {
    private let fileStore: ArchiveFileStore
    private let session: URLSession

    public init(fileStore: ArchiveFileStore, session: URLSession = .shared) {
        self.fileStore = fileStore
        self.session = session
    }

    public func archive(story: Story, settings: DownloadSettings) async throws -> (ArchivedArticle?, OfflineStatus) {
        guard let rawURL = story.url else {
            return (nil, .commentsOnlyPaywalled)
        }
        let url = URLSanitizer.sanitize(rawURL)

        if let pdfAbort = try await preflightPDFSizeIfNeeded(url: url, settings: settings), pdfAbort {
            return (nil, .commentsOnlyPaywalled)
        }

        let request = makeRequest(url: url, settings: settings, timeout: 20)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            return (nil, .failed)
        }

        if [401, 402, 403, 429].contains(http.statusCode) {
            return (nil, .commentsOnlyPaywalled)
        }

        let mimeType = http.mimeType?.lowercased() ?? ""
        if mimeType.contains("pdf") || url.pathExtension.lowercased() == "pdf" {
            return try await archivePDF(data: data, url: url, story: story, settings: settings)
        }

        return try await archiveHTML(data: data, url: url, story: story, settings: settings)
    }

    private func makeRequest(url: URL, settings: DownloadSettings, timeout: TimeInterval, method: String = "GET") -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.allowsExpensiveNetworkAccess = !settings.wifiOnly
        request.allowsConstrainedNetworkAccess = !settings.respectLowDataMode
        return request
    }

    private func preflightPDFSizeIfNeeded(url: URL, settings: DownloadSettings) async throws -> Bool? {
        guard url.pathExtension.lowercased() == "pdf" else { return nil }
        let headRequest = makeRequest(url: url, settings: settings, timeout: 10, method: "HEAD")
        guard let (_, response) = try? await session.data(for: headRequest),
              let http = response as? HTTPURLResponse else {
            return nil
        }
        if http.expectedContentLength > 0 && http.expectedContentLength > settings.maxPDFBytes {
            return true
        }
        return false
    }

    private func archivePDF(
        data: Data,
        url: URL,
        story: Story,
        settings: DownloadSettings
    ) async throws -> (ArchivedArticle?, OfflineStatus) {
        guard Int64(data.count) <= settings.maxPDFBytes else {
            return (nil, .commentsOnlyPaywalled)
        }
        let pdfURL = try await fileStore.writeFile(data, storyID: story.id, filename: "article.pdf")
        let extractedText = PDFDocument(data: data)?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let plainText = (extractedText?.isEmpty == false ? extractedText : nil) ?? story.title
        let wordCount = plainText.split(whereSeparator: \.isWhitespace).count
        let readingMinutes = max(1, wordCount / 220)

        let archive = ArchivedArticle(
            storyID: story.id,
            sourceURL: url,
            extractedTitle: story.title,
            pdfPath: pdfURL.lastPathComponent,
            plainText: plainText,
            estimatedReadingMinutes: readingMinutes,
            byteSize: Int64(data.count)
        )
        return (archive, .pdfCached)
    }

    private func archiveHTML(
        data: Data,
        url: URL,
        story: Story,
        settings: DownloadSettings
    ) async throws -> (ArchivedArticle?, OfflineStatus) {
        let html = String(bytes: data, encoding: .utf8) ?? String(bytes: data, encoding: .isoLatin1) ?? ""
        if Self.looksLikeAntiBotChallenge(html) {
            return (nil, .commentsOnlyPaywalled)
        }

        let readabilityResult = try? await extractWithReadability(html: html, baseURL: url)
        let candidateHTML = readabilityResult?.contentHTML ?? html
        let localized = try await localizeHTML(
            html: candidateHTML,
            baseURL: url,
            storyID: story.id,
            settings: settings
        )

        let readerData = Data(localized.cleanHTML.utf8)
        let readerURL = try await fileStore.writeFile(readerData, storyID: story.id, filename: "reader.html")

        let effectivePlainText = readabilityResult?.textContent.isEmpty == false
            ? readabilityResult!.textContent
            : localized.plainText

        var webArchiveFilename: String?
        var webArchiveBytes: Int64 = 0
        var finalStatus: OfflineStatus = .readerCached

        let needsSPAFallback = effectivePlainText.trimmingCharacters(in: .whitespacesAndNewlines).count < 120
        if settings.archiveMode == .fullWebArchive || needsSPAFallback {
            if let archiveData = try? await captureWebArchive(
                url: url,
                stripTrackers: settings.stripTrackersBeforeArchive
            ) {
                let waURL = try await fileStore.writeFile(archiveData, storyID: story.id, filename: "page.webarchive")
                webArchiveFilename = waURL.lastPathComponent
                webArchiveBytes = Int64(archiveData.count)
                finalStatus = .webArchiveCached
            }
        }

        let wordCount = effectivePlainText.split(whereSeparator: \.isWhitespace).count
        let readingMinutes = max(1, wordCount / 220)

        let archived = ArchivedArticle(
            storyID: story.id,
            sourceURL: url,
            extractedTitle: readabilityResult?.title?.isEmpty == false ? readabilityResult!.title! : story.title,
            byline: readabilityResult?.byline,
            excerpt: readabilityResult?.excerpt,
            readerHTMLPath: readerURL.lastPathComponent,
            webArchivePath: webArchiveFilename,
            plainText: effectivePlainText,
            estimatedReadingMinutes: readingMinutes,
            byteSize: Int64(readerData.count) + localized.imageBytes + webArchiveBytes
        )
        return (archived, finalStatus)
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
    private func extractWithReadability(html: String, baseURL: URL) async throws -> ReadabilityExtraction? {
        let bridge = ReadabilityBridge.shared
        guard bridge.isAvailable else { return nil }
        return try await bridge.extract(html: html, baseURL: baseURL)
    }

    private func localizeHTML(
        html: String,
        baseURL: URL,
        storyID: Int,
        settings: DownloadSettings
    ) async throws -> LocalizedHTMLResult {
        let doc = try SwiftSoup.parse(html, baseURL.absoluteString)
        try doc.select("script, style, nav, footer, aside, iframe, noscript").remove()

        var totalImageBytes: Int64 = 0
        let images = try doc.select("img[src]")
        for (index, img) in images.array().prefix(30).enumerated() {
            let src = try img.attr("abs:src")
            guard let imgURL = URL(string: src) else { continue }
            let req = makeRequest(url: imgURL, settings: settings, timeout: 10)
            if let (imgData, imgResponse) = try? await session.data(for: req), imgData.count <= 4_000_000 {
                let ext = Self.imageFileExtension(mimeType: imgResponse.mimeType, url: imgURL)
                let filename = "img_\(index).\(ext)"
                _ = try await fileStore.writeFile(imgData, storyID: storyID, filename: filename)
                try img.attr("src", filename)
                totalImageBytes += Int64(imgData.count)
            }
        }

        let bodyHTML = try doc.body()?.html() ?? html
        let plainText = try doc.body()?.text() ?? ""
        return LocalizedHTMLResult(cleanHTML: bodyHTML, plainText: plainText, imageBytes: totalImageBytes)
    }

    @MainActor
    private func captureWebArchive(url: URL, stripTrackers: Bool) async throws -> Data {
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
