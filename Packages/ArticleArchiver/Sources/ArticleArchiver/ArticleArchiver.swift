import Foundation
import HNCore
import OfflineStorage
import SwiftSoup
import WebKit

/// Orchestrates full-page offline archiving:
/// 1. PDF links -> streamed directly to disk for native PDFKit rendering.
/// 2. Standard HTML -> tries bundled Readability.js first via `ReadabilityBridge`,
///    then falls back to `SwiftSoup` cleanup + local image rewriting.
/// 3. Full WebArchive mode -> offscreen `WKWebView.createWebArchiveData()` with optional
///    `WKContentRuleList` tracker/ad blocking.
/// 4. Paywalls / 401-403-429 -> gracefully marked `commentsOnlyPaywalled` while preserving comments.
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

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.allowsExpensiveNetworkAccess = !settings.wifiOnly
        request.allowsConstrainedNetworkAccess = false

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            return (nil, .failed)
        }

        if [401, 402, 403, 429].contains(http.statusCode) {
            return (nil, .commentsOnlyPaywalled)
        }

        let mimeType = http.mimeType?.lowercased() ?? ""

        // 1. Native PDF path
        if mimeType.contains("pdf") || url.pathExtension.lowercased() == "pdf" {
            guard Int64(data.count) <= settings.maxPDFBytes else {
                return (nil, .commentsOnlyPaywalled)
            }
            let pdfURL = try await fileStore.writeFile(data, storyID: story.id, filename: "article.pdf")
            let archive = ArchivedArticle(
                storyID: story.id,
                sourceURL: url,
                extractedTitle: story.title,
                pdfPath: pdfURL.lastPathComponent,
                plainText: story.title,
                estimatedReadingMinutes: 10,
                byteSize: Int64(data.count)
            )
            return (archive, .pdfCached)
        }

        // 2. HTML Reader extraction (Readability.js when bundled -> SwiftSoup fallback) + local image caching
        let html = String(decoding: data, as: UTF8.self)
        let readabilityResult = try? await extractWithReadability(html: html, baseURL: url)
        let candidateHTML = readabilityResult?.contentHTML ?? html
        let (cleanHTML, plainText, totalImageBytes) = try await localizeHTML(
            html: candidateHTML,
            baseURL: url,
            storyID: story.id,
            wifiOnly: settings.wifiOnly
        )

        let readerData = Data(cleanHTML.utf8)
        let readerURL = try await fileStore.writeFile(readerData, storyID: story.id, filename: "reader.html")

        var webArchiveFilename: String?
        var webArchiveBytes: Int64 = 0
        var finalStatus: OfflineStatus = .readerCached

        // 3. Optional Full-Page WebArchive capture via offscreen WKWebView + tracker blocker
        if settings.archiveMode == .fullWebArchive {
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

        let effectivePlainText = readabilityResult?.textContent.isEmpty == false
            ? readabilityResult!.textContent
            : plainText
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
            byteSize: Int64(readerData.count) + totalImageBytes + webArchiveBytes
        )
        return (archived, finalStatus)
    }

    @MainActor
    private func extractWithReadability(html: String, baseURL: URL) async throws -> ReadabilityExtraction? {
        let bridge = ReadabilityBridge()
        guard bridge.isAvailable else { return nil }
        return try await bridge.extract(html: html, baseURL: baseURL)
    }

    private func localizeHTML(
        html: String,
        baseURL: URL,
        storyID: Int,
        wifiOnly: Bool
    ) async throws -> (cleanHTML: String, plainText: String, imageBytes: Int64) {
        let doc = try SwiftSoup.parse(html, baseURL.absoluteString)
        try doc.select("script, style, nav, footer, aside, iframe, noscript").remove()

        var totalImageBytes: Int64 = 0
        let images = try doc.select("img[src]")
        for (index, img) in images.array().prefix(30).enumerated() {
            let src = try img.attr("abs:src")
            guard let imgURL = URL(string: src) else { continue }
            var req = URLRequest(url: imgURL, timeoutInterval: 10)
            req.allowsExpensiveNetworkAccess = !wifiOnly
            if let (imgData, _) = try? await session.data(for: req), imgData.count <= 4_000_000 {
                let filename = "img_\(index).dat"
                _ = try await fileStore.writeFile(imgData, storyID: storyID, filename: filename)
                try img.attr("src", filename)
                totalImageBytes += Int64(imgData.count)
            }
        }

        let bodyHTML = try doc.body()?.html() ?? html
        let plainText = try doc.body()?.text() ?? ""
        return (bodyHTML, plainText, totalImageBytes)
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

    func waitForLoad(timeoutSeconds: UInt64) async throws {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                if let pending = self.continuation {
                    self.continuation = nil
                    pending.resume(throwing: URLError(.timedOut))
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        continuation?.resume()
        continuation = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        continuation?.resume(throwing: error)
        continuation = nil
    }
}
