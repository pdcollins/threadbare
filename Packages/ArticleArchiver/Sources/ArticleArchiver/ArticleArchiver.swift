import Foundation
import HNCore
import OfflineStorage
import PDFKit
import SwiftSoup
import WebKit

struct HTTPFetchResult: Sendable {
    let data: Data
    let response: URLResponse
    let resolvedURL: URL
}

struct LocalizationContext: Sendable {
    let baseURL: URL
    let storyID: Int
    let articleTitle: String
    let heroImageURL: URL?
    let settings: DownloadSettings
}

struct WebArchiveCaptureResult: Sendable {
    let filename: String?
    let bytes: Int64
    let status: OfflineStatus
}

struct DownloadedImageAsset: Sendable {
    let sourceURL: URL
    let fileURL: URL
    let bytes: Int64
    let contentHash: String
}

struct LocalizedHTMLResult: Sendable {
    let cleanHTML: String
    let plainText: String
    let imageBytes: Int64
}

/// Orchestrates full-page offline archiving:
/// 1. PDF links -> HEAD size preflight + streamed to disk with PDFKit text extraction for FTS5.
/// 2. Standard HTML -> bundled Readability.js via `ReadabilityBridge` + `og:image` hero +
///    lazy-loaded image (`data-src`, `srcset`, `<picture>`) resolution & local caching.
/// 3. Full WebArchive mode (or JS-heavy SPA fallback) -> offscreen `WKWebView.createWebArchiveData()` with tracker blocking.
/// 4. Paywalls & anti-bot challenges -> gracefully marked `commentsOnlyPaywalled` while preserving comments.
public actor ArticleArchiver {
    let fileStore: ArchiveFileStore
    let session: URLSession
    var inFlightProcessing: [Int: (task: Task<(ArchivedArticle?, OfflineStatus), Error>, waiters: Int)] = [:]

    public init(fileStore: ArchiveFileStore, session: URLSession = .shared) {
        self.fileStore = fileStore
        self.session = session
    }

    public func archive(story: Story, settings: DownloadSettings) async throws -> (ArchivedArticle?, OfflineStatus) {
        guard let rawURL = story.url else {
            return (nil, .commentsOnlyPaywalled)
        }
        return try await archiveURL(
            rawURL,
            storyID: story.id,
            fallbackTitle: story.title,
            settings: settings
        )
    }

    /// Archives any arbitrary web URL (used both for HN stories and in-app linked-article ripping).
    public func archiveURL(
        _ rawURL: URL,
        storyID: Int,
        fallbackTitle: String,
        settings: DownloadSettings
    ) async throws -> (ArchivedArticle?, OfflineStatus) {
        await fileStore.beginProtecting(storyID: storyID)
        defer { Task { await fileStore.endProtecting(storyID: storyID) } }
        guard let scheme = rawURL.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return (nil, .failed)
        }
        let url = URLSanitizer.sanitize(rawURL)

        if let specialized = await resolveSpecializedPayload(url: url, fallbackTitle: fallbackTitle, settings: settings) {
            return try await archiveStructuredPayload(specialized, originalURL: url, storyID: storyID, settings: settings)
        }
        if SocialPostArchiver.unsupportedPlatformName(for: url) != nil {
            return (nil, .commentsOnlyPaywalled)
        }

        if let pdfAbort = try await preflightPDFSizeIfNeeded(url: url, settings: settings), pdfAbort {
            return (nil, .commentsOnlyPaywalled)
        }

        let fetchResult = try await fetchDataWithHTTPSUpgrade(url: url, settings: settings, timeout: 20)
        guard let http = fetchResult.response as? HTTPURLResponse else {
            return (nil, .failed)
        }

        if [401, 402, 403, 429].contains(http.statusCode) {
            return (nil, .commentsOnlyPaywalled)
        }
        guard (200...299).contains(http.statusCode) else {
            return (nil, .failed)
        }

        let mimeType = http.mimeType?.lowercased() ?? ""
        if mimeType.contains("pdf") || fetchResult.resolvedURL.pathExtension.lowercased() == "pdf" {
            return try await archivePDF(data: fetchResult.data, url: fetchResult.resolvedURL, storyID: storyID, fallbackTitle: fallbackTitle, settings: settings)
        }

        return try await archiveHTML(data: fetchResult.data, url: fetchResult.resolvedURL, storyID: storyID, fallbackTitle: fallbackTitle, settings: settings)
    }

    /// For cleartext `http://` links (like `righto.com`), tries upgrading to `https://` first and
    /// transparently falls back to `http://` ONLY on non-cancellation transport/TLS errors.
    /// Uses off-actor chunked streaming (`BoundedHTTPDownloader`) so huge files never cause Jetsam OOM
    /// crashes and downloads never contend on the `ArticleArchiver` actor.
    nonisolated func fetchDataWithHTTPSUpgrade(
        url: URL,
        settings: DownloadSettings,
        timeout: TimeInterval,
        maxBytes: Int64? = nil
    ) async throws -> HTTPFetchResult {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw URLError(.unsupportedURL)
        }
        let byteCap = maxBytes ?? max(settings.maxPDFBytes, 20_000_000)
        if scheme == "http",
           var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            comps.scheme = "https"
            if let httpsURL = comps.url {
                do {
                    let req = makeRequest(url: httpsURL, settings: settings, timeout: timeout)
                    let (data, response) = try await BoundedHTTPDownloader.fetch(using: session, request: req, maxBytes: byteCap)
                    if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                        return HTTPFetchResult(data: data, response: response, resolvedURL: response.url ?? httpsURL)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Fall through to original HTTP URL on TLS/connection failure
                }
            }
        }
        let req = makeRequest(url: url, settings: settings, timeout: timeout)
        let (data, response) = try await BoundedHTTPDownloader.fetch(using: session, request: req, maxBytes: byteCap)
        return HTTPFetchResult(data: data, response: response, resolvedURL: response.url ?? url)
    }

    nonisolated func makeRequest(url: URL, settings: DownloadSettings, timeout: TimeInterval, method: String = "GET") -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.allowsExpensiveNetworkAccess = !settings.wifiOnly
        request.allowsConstrainedNetworkAccess = !settings.respectLowDataMode
        return request
    }

    func preflightPDFSizeIfNeeded(url: URL, settings: DownloadSettings) async throws -> Bool? {
        guard url.pathExtension.lowercased() == "pdf" else { return nil }
        var targetURL = url
        if targetURL.scheme?.lowercased() == "http",
           var comps = URLComponents(url: targetURL, resolvingAgainstBaseURL: false) {
            comps.scheme = "https"
            if let upgraded = comps.url { targetURL = upgraded }
        }
        let headRequest = makeRequest(url: targetURL, settings: settings, timeout: 10, method: "HEAD")
        guard let (_, response) = try? await session.data(for: headRequest),
              let http = response as? HTTPURLResponse else {
            return nil
        }
        if http.expectedContentLength > 0 && http.expectedContentLength > settings.maxPDFBytes {
            return true
        }
        return false
    }

    func archivePDF(
        data: Data,
        url: URL,
        storyID: Int,
        fallbackTitle: String,
        settings: DownloadSettings
    ) async throws -> (ArchivedArticle?, OfflineStatus) {
        guard Int64(data.count) <= settings.maxPDFBytes else {
            return (nil, .commentsOnlyPaywalled)
        }
        let pdfURL = try await fileStore.writeFile(data, storyID: storyID, filename: "article.pdf")
        let extractedText = PDFDocument(url: pdfURL)?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let plainText = (extractedText?.isEmpty == false ? extractedText : nil) ?? fallbackTitle
        let wordCount = plainText.split(whereSeparator: \.isWhitespace).count
        let readingMinutes = max(1, wordCount / 220)

        let archive = ArchivedArticle(
            storyID: storyID,
            sourceURL: url,
            extractedTitle: fallbackTitle,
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
        storyID: Int,
        fallbackTitle: String,
        settings: DownloadSettings
    ) async throws -> (ArchivedArticle?, OfflineStatus) {
        let html = String(bytes: data, encoding: .utf8) ?? String(bytes: data, encoding: .isoLatin1) ?? ""
        if Self.looksLikeAntiBotChallenge(html) { return (nil, .commentsOnlyPaywalled) }

        let heroMetaURL = Self.extractHeroImageURL(from: html, baseURL: url)
        let readabilityResult = try? await extractWithReadability(
            html: html,
            baseURL: url,
            preserveDirectVideos: settings.enableOfflineVideoDownloads
        )
        let resolvedTitle = readabilityResult?.title?.isEmpty == false ? readabilityResult!.title! : fallbackTitle
        let context = LocalizationContext(baseURL: url, storyID: storyID, articleTitle: resolvedTitle, heroImageURL: heroMetaURL, settings: settings)
        let fallbackPreparedHTML = readabilityResult?.contentHTML ?? ArticleHTMLPreprocessor.prepareForReadability(
            html: html,
            baseURL: url,
            preserveDirectVideos: settings.enableOfflineVideoDownloads
        )
        let localized = try await localizeHTML(html: fallbackPreparedHTML, context: context)

        let effectivePlainText = readabilityResult?.textContent.isEmpty == false ? readabilityResult!.textContent : localized.plainText
        let hasUsableReaderBody = localized.plainText.trimmingCharacters(in: .whitespacesAndNewlines).count >= 20
            || localized.cleanHTML.contains("<img")
            || localized.cleanHTML.contains("<video")
        let capture = await captureWebArchiveIfNeeded(url: url, storyID: storyID, plainText: effectivePlainText, settings: settings)
        let canSaveWebFallback = data.count >= 64
        guard hasUsableReaderBody || capture.filename != nil || canSaveWebFallback else { return (nil, .failed) }

        let readerData = Data(localized.cleanHTML.utf8)
        let readerFilename: String? = hasUsableReaderBody
            ? (try await fileStore.writeFile(readerData, storyID: storyID, filename: "reader.html")).lastPathComponent
            : nil

        var effectiveWebFilename = capture.filename
        var effectiveWebBytes = capture.bytes
        if effectiveWebFilename == nil, canSaveWebFallback {
            if let fallbackURL = try? await fileStore.writeFile(data, storyID: storyID, filename: "web_fallback.html") {
                effectiveWebFilename = fallbackURL.lastPathComponent
                effectiveWebBytes = Int64(data.count)
            }
        }
        guard readerFilename != nil || effectiveWebFilename != nil else { return (nil, .failed) }

        let wordCount = effectivePlainText.split(whereSeparator: \.isWhitespace).count
        let header = await resolveFinalHeader(rawTitle: resolvedTitle, readability: readabilityResult, plainText: effectivePlainText, settings: settings)
        let archived = ArchivedArticle(
            storyID: storyID, sourceURL: url, extractedTitle: header.title, byline: header.author,
            excerpt: header.subtitle, readerHTMLPath: readerFilename, webArchivePath: effectiveWebFilename,
            plainText: effectivePlainText, estimatedReadingMinutes: max(1, wordCount / 220),
            byteSize: (readerFilename != nil ? Int64(readerData.count) : 0) + localized.imageBytes + effectiveWebBytes
        )
        let finalStatus: OfflineStatus = (readerFilename == nil && effectiveWebFilename != nil)
            ? .webArchiveOnly
            : (capture.filename != nil ? .webArchiveCached : .readerCached)
        return (archived, finalStatus)
    }
}

extension ArticleArchiver {
    func archiveStructuredPayload(
        _ payload: StructuredArchivePayload,
        originalURL: URL,
        storyID: Int,
        settings: DownloadSettings
    ) async throws -> (ArchivedArticle?, OfflineStatus) {
        let context = LocalizationContext(
            baseURL: payload.baseURL, storyID: storyID, articleTitle: payload.title,
            heroImageURL: nil, settings: settings
        )
        let localized = try await localizeHTML(html: payload.html, context: context)
        let readerData = Data(localized.cleanHTML.utf8)
        let readerURL = try await fileStore.writeFile(readerData, storyID: storyID, filename: "reader.html")
        let effectiveText = localized.plainText.count > payload.plainText.count ? localized.plainText : payload.plainText
        let wordCount = effectiveText.split(whereSeparator: \.isWhitespace).count
        let archived = ArchivedArticle(
            storyID: storyID, sourceURL: originalURL, extractedTitle: payload.title,
            byline: payload.byline, excerpt: payload.excerpt,
            readerHTMLPath: readerURL.lastPathComponent, webArchivePath: nil,
            plainText: effectiveText, estimatedReadingMinutes: max(1, wordCount / 220),
            byteSize: Int64(readerData.count) + localized.imageBytes
        )
        return (archived, .readerCached)
    }

    func captureWebArchiveIfNeeded(
        url: URL,
        storyID: Int,
        plainText: String,
        settings: DownloadSettings
    ) async -> WebArchiveCaptureResult {
        let needsSPAFallback = plainText.trimmingCharacters(in: .whitespacesAndNewlines).count < 120
        guard settings.archiveMode == .fullWebArchive || needsSPAFallback else {
            return WebArchiveCaptureResult(filename: nil, bytes: 0, status: .readerCached)
        }
        guard let archiveData = try? await captureWebArchive(
            url: url,
            stripTrackers: settings.stripTrackersBeforeArchive,
            allowsExpensiveNetworkAccess: !settings.wifiOnly,
            allowsConstrainedNetworkAccess: !settings.respectLowDataMode
        ), let waURL = try? await fileStore.writeFile(archiveData, storyID: storyID, filename: "page.webarchive") else {
            return WebArchiveCaptureResult(filename: nil, bytes: 0, status: .readerCached)
        }
        return WebArchiveCaptureResult(filename: waURL.lastPathComponent, bytes: Int64(archiveData.count), status: .webArchiveCached)
    }

    func resolveFinalHeader(
        rawTitle: String,
        readability: ReadabilityExtraction?,
        plainText: String,
        settings: DownloadSettings
    ) async -> NormalizedEditorialHeader {
        if settings.enableOnDeviceIntelligenceCleaning {
            return await ArticleIntelligenceCleaner.normalizeHeaderMetadata(
                rawTitle: rawTitle,
                existingByline: readability?.byline,
                existingExcerpt: readability?.excerpt,
                bodyPlainText: plainText
            )
        }
        return NormalizedEditorialHeader(title: rawTitle, subtitle: readability?.excerpt, author: readability?.byline)
    }
}
