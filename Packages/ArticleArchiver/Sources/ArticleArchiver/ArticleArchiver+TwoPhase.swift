import Foundation
import HNCore
import OfflineStorage
import SwiftSoup

public struct RawArticleManifest: Codable, Sendable {
    public let storyID: Int
    public let sourceURL: URL
    public let fallbackTitle: String
    public let rawHTMLFilename: String
    public let heroImageFilename: String?
    public let imageFilesByCanonicalKey: [String: String]
    public let videoFilesByURL: [String: String]?
    public let videoPosterFilesByURL: [String: String]?
    public let downloadedBytes: Int64
    public let fetchedAt: Date
    public let presetByline: String?
    public let presetExcerpt: String?
    public let skipReadability: Bool?

    public init(
        storyID: Int, sourceURL: URL, fallbackTitle: String, rawHTMLFilename: String,
        heroImageFilename: String?, imageFilesByCanonicalKey: [String: String],
        videoFilesByURL: [String: String]? = nil, videoPosterFilesByURL: [String: String]? = nil,
        downloadedBytes: Int64, fetchedAt: Date,
        presetByline: String? = nil, presetExcerpt: String? = nil, skipReadability: Bool? = nil
    ) {
        self.storyID = storyID; self.sourceURL = sourceURL; self.fallbackTitle = fallbackTitle
        self.rawHTMLFilename = rawHTMLFilename; self.heroImageFilename = heroImageFilename
        self.imageFilesByCanonicalKey = imageFilesByCanonicalKey
        self.videoFilesByURL = videoFilesByURL; self.videoPosterFilesByURL = videoPosterFilesByURL
        self.downloadedBytes = downloadedBytes; self.fetchedAt = fetchedAt
        self.presetByline = presetByline; self.presetExcerpt = presetExcerpt; self.skipReadability = skipReadability
    }
}

public enum RawFetchOutcome: Sendable {
    case stagedHTML(RawArticleManifest)
    case immediateArchive(ArchivedArticle, OfflineStatus)
    case unavailable(OfflineStatus)
}

extension ArticleArchiver {
    public static let rawManifestFilename = "raw_manifest.json"
    public static let rawHTMLFilename = "raw.html"

    public func hasStagedRawPayload(storyID: Int) async -> Bool {
        guard let dir = try? await fileStore.storyDirectory(for: storyID) else { return false }
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent(Self.rawManifestFilename).path)
    }

    public func loadStagedManifest(storyID: Int) async -> RawArticleManifest? {
        guard let dir = try? await fileStore.storyDirectory(for: storyID),
              let data = try? Data(contentsOf: dir.appendingPathComponent(Self.rawManifestFilename)) else {
            return nil
        }
        return try? JSONDecoder().decode(RawArticleManifest.self, from: data)
    }

    /// **Phase 1 (Network Only):** Downloads raw HTML (or PDF) + all full-resolution article images to disk
    /// with ZERO Readability.js, Apple Intelligence, or WebArchive blocking so all bytes are secured before signal drops.
    public func fetchRawURL(
        _ rawURL: URL,
        storyID: Int,
        fallbackTitle: String,
        settings: DownloadSettings
    ) async throws -> RawFetchOutcome {
        await fileStore.beginProtecting(storyID: storyID)
        defer { Task { await fileStore.endProtecting(storyID: storyID) } }
        let url = URLSanitizer.sanitize(rawURL)
        if let specialized = await resolveSpecializedPayload(url: url, fallbackTitle: fallbackTitle, settings: settings) {
            return try await stageStructuredHTMLPayload(specialized, originalURL: url, storyID: storyID, settings: settings)
        }
        if SocialPostArchiver.unsupportedPlatformName(for: url) != nil {
            return .unavailable(.commentsOnlyPaywalled)
        }
        if let pdfAbort = try await preflightPDFSizeIfNeeded(url: url, settings: settings), pdfAbort {
            return .unavailable(.commentsOnlyPaywalled)
        }

        let fetchResult = try await fetchDataWithHTTPSUpgrade(url: url, settings: settings, timeout: 18)
        guard let http = fetchResult.response as? HTTPURLResponse else { return .unavailable(.failed) }
        if [401, 402, 403, 429].contains(http.statusCode) { return .unavailable(.commentsOnlyPaywalled) }
        guard (200...299).contains(http.statusCode) else { return .unavailable(.failed) }

        let mimeType = http.mimeType?.lowercased() ?? ""
        if mimeType.contains("pdf") || fetchResult.resolvedURL.pathExtension.lowercased() == "pdf" {
            let (pdfArchive, status) = try await archivePDF(
                data: fetchResult.data, url: fetchResult.resolvedURL, storyID: storyID, fallbackTitle: fallbackTitle, settings: settings
            )
            return pdfArchive.map { .immediateArchive($0, status) } ?? .unavailable(status)
        }
        return try await stageRawHTMLPayload(
            data: fetchResult.data, url: fetchResult.resolvedURL, storyID: storyID, fallbackTitle: fallbackTitle, settings: settings
        )
    }

    /// **Phase 2 (100% Offline Processing):** Runs Readability.js, HTML sanitization, image linking/filtering,
    /// and on-device Apple Intelligence entirely from disk with zero network required.
    /// If cancelled mid-flight (e.g., app backgrounded), preserves all staged files on disk untouched so
    /// processing resumes seamlessly when the app returns to the foreground.
    public func processStagedArticleOffline(
        storyID: Int,
        settings: DownloadSettings,
        allowOnlineWebArchive: Bool = false
    ) async throws -> (ArchivedArticle?, OfflineStatus) {
        guard !Task.isCancelled else { return (nil, .stagedPendingProcessing) }
        await fileStore.beginProtecting(storyID: storyID)
        defer { Task { await fileStore.endProtecting(storyID: storyID) } }
        guard let manifest = await loadStagedManifest(storyID: storyID) else { return (nil, .failed) }
        let dir = try await fileStore.storyDirectory(for: storyID)
        guard let rawData = try? Data(contentsOf: dir.appendingPathComponent(manifest.rawHTMLFilename)) else {
            return (nil, .failed)
        }
        let html = String(bytes: rawData, encoding: .utf8) ?? String(bytes: rawData, encoding: .isoLatin1) ?? ""
        let preserveVideos = settings.enableOfflineVideoDownloads || !(manifest.videoFilesByURL ?? [:]).isEmpty
        let readabilityResult: ReadabilityExtraction? = manifest.skipReadability == true
            ? nil
            : (try? await extractWithReadability(html: html, baseURL: manifest.sourceURL, preserveDirectVideos: preserveVideos))
        guard !Task.isCancelled else { return (nil, .stagedPendingProcessing) }

        let resolvedTitle = readabilityResult?.title?.isEmpty == false ? readabilityResult!.title! : manifest.fallbackTitle
        let baseHTML = manifest.skipReadability == true
            ? html
            : (readabilityResult?.contentHTML ?? ArticleHTMLPreprocessor.prepareForReadability(
                html: html, baseURL: manifest.sourceURL, preserveDirectVideos: preserveVideos
            ))

        let finalized = try await Self.finalizeOfflineDOM(
            contentHTML: baseHTML, manifest: manifest, articleTitle: resolvedTitle, directory: dir, settings: settings
        )
        guard !Task.isCancelled else { return (nil, .stagedPendingProcessing) }

        let plainText = readabilityResult?.textContent.isEmpty == false ? readabilityResult!.textContent : finalized.bodyText
        let hasUsableReaderBody = finalized.bodyText.trimmingCharacters(in: .whitespacesAndNewlines).count >= 20
            || finalized.cleanHTML.contains("<img") || finalized.cleanHTML.contains("<video")

        let capture = allowOnlineWebArchive && manifest.skipReadability != true
            ? await captureWebArchiveIfNeeded(url: manifest.sourceURL, storyID: storyID, plainText: plainText, settings: settings)
            : WebArchiveCaptureResult(filename: nil, bytes: 0, status: .readerCached)
        guard !Task.isCancelled else { return (nil, .stagedPendingProcessing) }

        guard hasUsableReaderBody || capture.filename != nil else {
            cleanupUnusedStagedFiles(in: dir, manifest: manifest, keptFilenames: [])
            return (nil, .failed)
        }

        let header = manifest.skipReadability == true
            ? NormalizedEditorialHeader(title: resolvedTitle, subtitle: manifest.presetExcerpt, author: manifest.presetByline)
            : await resolveFinalHeader(rawTitle: resolvedTitle, readability: readabilityResult, plainText: plainText, settings: settings)
        guard !Task.isCancelled else { return (nil, .stagedPendingProcessing) }

        let readerData = Data(finalized.cleanHTML.utf8)
        let readerFilename: String? = hasUsableReaderBody
            ? (try await fileStore.writeFile(readerData, storyID: storyID, filename: "reader.html")).lastPathComponent : nil

        // When formatted offline (e.g. Airplane Mode) without a live `.webarchive` capture,
        // preserve `raw.html` as `web_fallback.html` so both Reader and Web tabs remain usable offline.
        var effectiveWebFilename = capture.filename
        var effectiveWebBytes = capture.bytes
        if effectiveWebFilename == nil, manifest.skipReadability != true, rawData.count >= 64 {
            if let fallbackURL = try? await fileStore.writeFile(rawData, storyID: storyID, filename: "web_fallback.html") {
                effectiveWebFilename = fallbackURL.lastPathComponent
                effectiveWebBytes = Int64(rawData.count)
            }
        }

        cleanupUnusedStagedFiles(in: dir, manifest: manifest, keptFilenames: finalized.keptFilenames)
        let archived = ArchivedArticle(
            storyID: storyID, sourceURL: manifest.sourceURL, extractedTitle: header.title,
            byline: header.author, excerpt: header.subtitle, readerHTMLPath: readerFilename, webArchivePath: effectiveWebFilename,
            plainText: plainText, estimatedReadingMinutes: max(1, plainText.split(whereSeparator: \.isWhitespace).count / 220),
            byteSize: (readerFilename != nil ? Int64(readerData.count) : 0) + stagedKeptImageBytes(in: dir, filenames: finalized.keptFilenames) + effectiveWebBytes
        )
        let finalStatus: OfflineStatus = (readerFilename == nil && effectiveWebFilename != nil)
            ? .webArchiveOnly
            : (capture.filename != nil ? .webArchiveCached : .readerCached)
        return (archived, finalStatus)
    }
}

private struct StagedImageDownloadResult: Sendable {
    let heroFilename: String?; let filesByKey: [String: String]; let totalBytes: Int64
}

private struct FinalizedOfflineDOM: Sendable {
    let cleanHTML: String; let bodyText: String; let keptFilenames: Set<String>
}

private struct StagedImageTask: Sendable {
    let stem: String; let canonicalKey: String; let candidates: [URL]; let isHero: Bool
}

private extension ArticleArchiver {
    func stageStructuredHTMLPayload(
        _ input: StructuredArchivePayload,
        originalURL: URL,
        storyID: Int,
        settings: DownloadSettings
    ) async throws -> RawFetchOutcome {
        let data = Data(input.html.utf8)
        _ = try await fileStore.writeFile(data, storyID: storyID, filename: Self.rawHTMLFilename)
        let stagedImages = await downloadStagedImages(from: input.html, baseURL: input.baseURL, storyID: storyID, settings: settings)
        let stagedVideos = await downloadStagedVideos(from: input.html, baseURL: input.baseURL, storyID: storyID, settings: settings)
        let manifest = RawArticleManifest(
            storyID: storyID, sourceURL: originalURL, fallbackTitle: input.title,
            rawHTMLFilename: Self.rawHTMLFilename, heroImageFilename: nil,
            imageFilesByCanonicalKey: stagedImages.filesByKey,
            videoFilesByURL: stagedVideos.videoFilesByURL.isEmpty ? nil : stagedVideos.videoFilesByURL,
            videoPosterFilesByURL: stagedVideos.posterFilesByURL.isEmpty ? nil : stagedVideos.posterFilesByURL,
            downloadedBytes: Int64(data.count) + stagedImages.totalBytes + stagedVideos.totalBytes, fetchedAt: .now,
            presetByline: input.byline, presetExcerpt: input.excerpt, skipReadability: true
        )
        let manifestData = try JSONEncoder().encode(manifest)
        _ = try await fileStore.writeFile(manifestData, storyID: storyID, filename: Self.rawManifestFilename)
        return .stagedHTML(manifest)
    }

    func stageRawHTMLPayload(
        data: Data, url: URL, storyID: Int, fallbackTitle: String, settings: DownloadSettings
    ) async throws -> RawFetchOutcome {
        let html = String(bytes: data, encoding: .utf8) ?? String(bytes: data, encoding: .isoLatin1) ?? ""
        if Self.looksLikeAntiBotChallenge(html) { return .unavailable(.commentsOnlyPaywalled) }

        _ = try await fileStore.writeFile(data, storyID: storyID, filename: Self.rawHTMLFilename)
        let stagedImages = await downloadStagedImages(from: html, baseURL: url, storyID: storyID, settings: settings)
        let stagedVideos = await downloadStagedVideos(from: html, baseURL: url, storyID: storyID, settings: settings)
        let manifest = RawArticleManifest(
            storyID: storyID, sourceURL: url, fallbackTitle: fallbackTitle,
            rawHTMLFilename: Self.rawHTMLFilename, heroImageFilename: stagedImages.heroFilename,
            imageFilesByCanonicalKey: stagedImages.filesByKey,
            videoFilesByURL: stagedVideos.videoFilesByURL.isEmpty ? nil : stagedVideos.videoFilesByURL,
            videoPosterFilesByURL: stagedVideos.posterFilesByURL.isEmpty ? nil : stagedVideos.posterFilesByURL,
            downloadedBytes: Int64(data.count) + stagedImages.totalBytes + stagedVideos.totalBytes, fetchedAt: .now
        )
        let manifestData = try JSONEncoder().encode(manifest)
        _ = try await fileStore.writeFile(manifestData, storyID: storyID, filename: Self.rawManifestFilename)
        return .stagedHTML(manifest)
    }

    func downloadStagedImages(
        from html: String,
        baseURL: URL,
        storyID: Int,
        settings: DownloadSettings
    ) async -> StagedImageDownloadResult {
        let tasks = Self.extractImageDownloadTasks(from: html, baseURL: baseURL)
        guard !tasks.isEmpty else { return StagedImageDownloadResult(heroFilename: nil, filesByKey: [:], totalBytes: 0) }

        var filesByKey: [String: String] = [:]
        var seenHashes = Set<String>()
        var heroFilename: String?
        var totalBytes: Int64 = 0

        await withTaskGroup(of: (StagedImageTask, DownloadedImageAsset?).self) { group in
            var iterator = tasks.makeIterator()
            for _ in 0..<4 {
                if let next = iterator.next() {
                    group.addTask { (next, await self.downloadBestImage(candidates: next.candidates, storyID: storyID, stem: next.stem, settings: settings)) }
                }
            }
            while let (task, asset) = await group.next() {
                if let asset {
                    if seenHashes.insert(asset.contentHash).inserted {
                        let filename = asset.fileURL.lastPathComponent
                        filesByKey[task.canonicalKey] = filename
                        filesByKey[Self.canonicalImageKey(for: asset.sourceURL)] = filename
                        totalBytes += asset.bytes
                        if task.isHero { heroFilename = filename }
                    } else {
                        try? FileManager.default.removeItem(at: asset.fileURL)
                    }
                }
                if let next = iterator.next() {
                    group.addTask { (next, await self.downloadBestImage(candidates: next.candidates, storyID: storyID, stem: next.stem, settings: settings)) }
                }
            }
        }
        return StagedImageDownloadResult(heroFilename: heroFilename, filesByKey: filesByKey, totalBytes: totalBytes)
    }

    static func extractImageDownloadTasks(from html: String, baseURL: URL) -> [StagedImageTask] {
        guard let doc = try? SwiftSoup.parse(html, baseURL.absoluteString) else { return [] }
        for selector in ["nav", "aside", "header", "footer", "[id*=sidebar]", "[role=complementary]"] {
            _ = try? doc.select(selector).remove()
        }
        ArticleHTMLSanitizer.removeChromeByClassTokens(
            in: doc,
            keywords: ["sidebar", "widget", "related", "teaser-feed"]
        )
        let container: Element? = (try? doc.select("article, .mdx-content, #content, .entry-content, .post-content, [itemprop=articleBody], main, [role=main]").first())
            ?? doc.body()
        let imgElements = Array(((try? container?.select("img").array()) ?? []).prefix(120))
        let resolved: [ObjectIdentifier: [URL]] = Dictionary(
            uniqueKeysWithValues: imgElements.map { (ObjectIdentifier($0), resolveFullResImageCandidates(for: $0, baseURL: baseURL)) }
        )
        let repeatedKeys = detectRepeatedImageKeys(in: imgElements, resolved: resolved)

        var seenKeys = Set<String>()
        var tasks: [StagedImageTask] = []
        if let heroURL = extractHeroImageURL(from: html, baseURL: baseURL) {
            let heroKey = canonicalImageKey(for: heroURL)
            if !repeatedKeys.contains(heroKey) && seenKeys.insert(heroKey).inserted {
                tasks.append(StagedImageTask(stem: "hero", canonicalKey: heroKey, candidates: [heroURL], isHero: true))
            }
        }
        for (index, img) in imgElements.enumerated() where tasks.count < 60 {
            guard let primary = resolved[ObjectIdentifier(img)]?.first else { continue }
            let key = canonicalImageKey(for: primary)
            guard !repeatedKeys.contains(key), seenKeys.insert(key).inserted else { continue }
            tasks.append(StagedImageTask(stem: "img_\(index)", canonicalKey: key, candidates: resolved[ObjectIdentifier(img)] ?? [], isHero: false))
        }
        return tasks
    }

    static func finalizeOfflineDOM(
        contentHTML: String,
        manifest: RawArticleManifest,
        articleTitle: String,
        directory: URL,
        settings: DownloadSettings
    ) async throws -> FinalizedOfflineDOM {
        let doc = try SwiftSoup.parse(contentHTML, manifest.sourceURL.absoluteString)
        let images = Array(try doc.select("img").array().prefix(60))
        let resolved: [ObjectIdentifier: [URL]] = Dictionary(
            uniqueKeysWithValues: images.map { (ObjectIdentifier($0), resolveFullResImageCandidates(for: $0, baseURL: manifest.sourceURL)) }
        )
        let repeatedKeys = detectRepeatedImageKeys(in: images, resolved: resolved)
        for img in images {
            if let first = resolved[ObjectIdentifier(img)]?.first, repeatedKeys.contains(canonicalImageKey(for: first)) {
                try? img.remove()
            }
        }
        try doc.select("picture source").remove()
        try ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: articleTitle)
        if settings.enableOnDeviceIntelligenceCleaning {
            await ArticleIntelligenceCleaner.pruneJunkBlocks(in: doc)
        }
        var keptFilenames = await linkOfflineImages(images, resolved: resolved, manifest: manifest, directory: directory, settings: settings)
        let keptVideos = materializeLocalVideoSlots(
            in: doc,
            videoFilesByURL: manifest.videoFilesByURL ?? [:],
            posterFilesByURL: manifest.videoPosterFilesByURL ?? [:],
            directory: directory
        )
        keptFilenames.formUnion(keptVideos)
        if let heroFile = manifest.heroImageFilename,
           !keptFilenames.contains(heroFile),
           FileManager.default.fileExists(atPath: directory.appendingPathComponent(heroFile).path) {
            keptFilenames.insert(heroFile)
            try doc.body()?.prepend("<figure class=\"tb-hero\"><img src=\"\(heroFile)\" alt=\"\" /></figure>")
        }
        return FinalizedOfflineDOM(
            cleanHTML: try doc.body()?.html() ?? contentHTML,
            bodyText: try doc.body()?.text() ?? "",
            keptFilenames: keptFilenames
        )
    }

    static func linkOfflineImages(
        _ images: [Element],
        resolved: [ObjectIdentifier: [URL]],
        manifest: RawArticleManifest,
        directory: URL,
        settings: DownloadSettings
    ) async -> Set<String> {
        var keptFilenames = Set<String>()
        var classifiedCount = 0
        for img in images where img.parent() != nil {
            let candidates = resolved[ObjectIdentifier(img)] ?? []
            let matchedFile = candidates.compactMap { manifest.imageFilesByCanonicalKey[Self.canonicalImageKey(for: $0)] }.first
            guard let filename = matchedFile, keptFilenames.insert(filename).inserted else {
                try? img.remove()
                continue
            }
            if settings.enableOnDeviceIntelligenceCleaning, settings.enableIntelligenceImageFiltering, classifiedCount < 8 {
                classifiedCount += 1
                let verdict = await ArticleIntelligenceCleaner.classifyAndDescribeImage(
                    at: directory.appendingPathComponent(filename),
                    existingAlt: try? img.attr("alt")
                )
                if !verdict.keepAsEditorialImage {
                    keptFilenames.remove(filename)
                    try? img.remove()
                    continue
                }
                if let alt = verdict.altText, !alt.isEmpty { _ = try? img.attr("alt", alt) }
            }
            _ = try? img.attr("src", filename)
            _ = try? img.removeAttr("srcset")
            _ = try? img.removeAttr("sizes")
            _ = try? img.removeAttr("loading")
        }
        return keptFilenames
    }

    func cleanupUnusedStagedFiles(in dir: URL, manifest: RawArticleManifest, keptFilenames: Set<String>) {
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: dir.appendingPathComponent(manifest.rawHTMLFilename))
        try? fileManager.removeItem(at: dir.appendingPathComponent(Self.rawManifestFilename))
        var allStaged = Set(manifest.imageFilesByCanonicalKey.values)
        if let videos = manifest.videoFilesByURL?.values { allStaged.formUnion(videos) }
        if let posters = manifest.videoPosterFilesByURL?.values { allStaged.formUnion(posters) }
        if let hero = manifest.heroImageFilename { allStaged.insert(hero) }
        for unused in allStaged.subtracting(keptFilenames) {
            try? fileManager.removeItem(at: dir.appendingPathComponent(unused))
        }
    }

    func stagedKeptImageBytes(in dir: URL, filenames: Set<String>) -> Int64 {
        filenames.reduce(Int64(0)) { partial, name in
            let size = (try? dir.appendingPathComponent(name).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return partial + Int64(size)
        }
    }
}
