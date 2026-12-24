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

    nonisolated public func hasStagedRawPayload(storyID: Int) -> Bool {
        let dir = fileStore.storyDirectoryURL(for: storyID)
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent(Self.rawManifestFilename).path)
    }

    public func loadStagedManifest(storyID: Int) async -> RawArticleManifest? {
        guard let dir = try? await fileStore.storyDirectory(for: storyID),
              let data = try? Data(contentsOf: dir.appendingPathComponent(Self.rawManifestFilename)) else {
            return nil
        }
        return try? JSONDecoder().decode(RawArticleManifest.self, from: data)
    }

    public func discardStagedManifest(storyID: Int) async {
        guard let dir = try? await fileStore.storyDirectory(for: storyID) else { return }
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(Self.rawManifestFilename))
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(Self.rawHTMLFilename))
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
        guard let scheme = rawURL.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return .unavailable(.failed)
        }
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
    /// Deduplicates concurrent calls per `storyID` so background-resume and user-tap never race on disk.
    public func processStagedArticleOffline(
        storyID: Int,
        settings: DownloadSettings,
        allowOnlineWebArchive: Bool = false
    ) async throws -> (ArchivedArticle?, OfflineStatus) {
        let task: Task<(ArchivedArticle?, OfflineStatus), Error>
        if var existing = inFlightProcessing[storyID] {
            existing.waiters += 1
            inFlightProcessing[storyID] = existing
            task = existing.task
        } else {
            let created = Task<(ArchivedArticle?, OfflineStatus), Error> {
                try await self.performProcessStagedArticleOffline(
                    storyID: storyID,
                    settings: settings,
                    allowOnlineWebArchive: allowOnlineWebArchive
                )
            }
            inFlightProcessing[storyID] = (task: created, waiters: 1)
            task = created
        }

        defer { releaseProcessingWaiter(storyID: storyID, task: task, cancelIfLast: false) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await self.releaseProcessingWaiter(storyID: storyID, task: task, cancelIfLast: true) }
        }
    }

    private func releaseProcessingWaiter(
        storyID: Int,
        task: Task<(ArchivedArticle?, OfflineStatus), Error>,
        cancelIfLast: Bool
    ) {
        guard var current = inFlightProcessing[storyID], current.task == task else { return }
        if cancelIfLast {
            if current.waiters <= 1 {
                current.task.cancel()
            }
            return
        }
        current.waiters -= 1
        if current.waiters <= 0 {
            inFlightProcessing.removeValue(forKey: storyID)
        } else {
            inFlightProcessing[storyID] = current
        }
    }

    private func performProcessStagedArticleOffline(
        storyID: Int,
        settings: DownloadSettings,
        allowOnlineWebArchive: Bool
    ) async throws -> (ArchivedArticle?, OfflineStatus) {
        guard !Task.isCancelled else { return (nil, .stagedPendingProcessing) }
        await fileStore.beginProtecting(storyID: storyID)
        defer { Task { await fileStore.endProtecting(storyID: storyID) } }
        guard let manifest = await loadStagedManifest(storyID: storyID) else {
            await discardStagedManifest(storyID: storyID)
            return (nil, .failed)
        }
        let dir = try await fileStore.storyDirectory(for: storyID)
        guard let rawData = try? Data(contentsOf: dir.appendingPathComponent(manifest.rawHTMLFilename)) else {
            cleanupUnusedStagedFiles(in: dir, manifest: manifest, keptFilenames: [])
            return (nil, .failed)
        }
        return try await finalizeStagedArticlePayload(
            StagedArticleFinalizeInput(
                rawData: rawData,
                manifest: manifest,
                storyID: storyID,
                dir: dir,
                settings: settings,
                allowOnlineWebArchive: allowOnlineWebArchive
            )
        )
    }

    private func finalizeStagedArticlePayload(_ input: StagedArticleFinalizeInput) async throws -> (ArchivedArticle?, OfflineStatus) {
        let html = String(bytes: input.rawData, encoding: .utf8) ?? String(bytes: input.rawData, encoding: .isoLatin1) ?? ""
        let preserveVideos = input.settings.enableOfflineVideoDownloads || !(input.manifest.videoFilesByURL ?? [:]).isEmpty
        let readabilityResult: ReadabilityExtraction? = input.manifest.skipReadability == true
            ? nil
            : (try? await extractWithReadability(html: html, baseURL: input.manifest.sourceURL, preserveDirectVideos: preserveVideos))
        guard !Task.isCancelled else { return (nil, .stagedPendingProcessing) }

        let resolvedTitle = readabilityResult?.title?.isEmpty == false ? readabilityResult!.title! : input.manifest.fallbackTitle
        let baseHTML = input.manifest.skipReadability == true
            ? html
            : (readabilityResult?.contentHTML ?? ArticleHTMLPreprocessor.prepareForReadability(
                html: html, baseURL: input.manifest.sourceURL, preserveDirectVideos: preserveVideos
            ))

        let finalized = try await Self.finalizeOfflineDOM(
            contentHTML: baseHTML, manifest: input.manifest, articleTitle: resolvedTitle, directory: input.dir, settings: input.settings
        )
        guard !Task.isCancelled else { return (nil, .stagedPendingProcessing) }

        let plainText = readabilityResult?.textContent.isEmpty == false ? readabilityResult!.textContent : finalized.bodyText
        let hasUsableReaderBody = finalized.bodyText.trimmingCharacters(in: .whitespacesAndNewlines).count >= 20
            || finalized.cleanHTML.contains("<img") || finalized.cleanHTML.contains("<video")
        let capture = input.allowOnlineWebArchive && input.manifest.skipReadability != true
            ? await captureWebArchiveIfNeeded(url: input.manifest.sourceURL, storyID: input.storyID, plainText: plainText, settings: input.settings)
            : WebArchiveCaptureResult(filename: nil, bytes: 0, status: .readerCached)
        guard !Task.isCancelled else { return (nil, .stagedPendingProcessing) }

        let canSaveWebFallback = input.manifest.skipReadability != true && input.rawData.count >= 64
        guard hasUsableReaderBody || capture.filename != nil || canSaveWebFallback else {
            cleanupUnusedStagedFiles(in: input.dir, manifest: input.manifest, keptFilenames: [])
            return (nil, .failed)
        }
        return try await persistFinalizedStagedArchive(
            StagedArchiveWriteInput(
                rawData: input.rawData, manifest: input.manifest, storyID: input.storyID, dir: input.dir,
                resolvedTitle: resolvedTitle, readability: readabilityResult, finalized: finalized,
                plainText: plainText, hasUsableReaderBody: hasUsableReaderBody, capture: capture, settings: input.settings
            )
        )
    }

    private func persistFinalizedStagedArchive(_ input: StagedArchiveWriteInput) async throws -> (ArchivedArticle?, OfflineStatus) {
        let header = input.manifest.skipReadability == true
            ? NormalizedEditorialHeader(title: input.resolvedTitle, subtitle: input.manifest.presetExcerpt, author: input.manifest.presetByline)
            : await resolveFinalHeader(rawTitle: input.resolvedTitle, readability: input.readability, plainText: input.plainText, settings: input.settings)
        guard !Task.isCancelled else { return (nil, .stagedPendingProcessing) }

        let readerData = Data(input.finalized.cleanHTML.utf8)
        let readerFilename: String? = input.hasUsableReaderBody
            ? (try await fileStore.writeFile(readerData, storyID: input.storyID, filename: "reader.html")).lastPathComponent : nil

        // Preserve `raw.html` as `web_fallback.html` whenever no live `.webarchive` was captured
        // so both Reader and Web tabs remain usable offline and unprocessable Reader posts never re-download.
        var effectiveWebFilename = input.capture.filename
        var effectiveWebBytes = input.capture.bytes
        if effectiveWebFilename == nil, input.manifest.skipReadability != true, input.rawData.count >= 64 {
            if let fallbackURL = try? await fileStore.writeFile(input.rawData, storyID: input.storyID, filename: "web_fallback.html") {
                effectiveWebFilename = fallbackURL.lastPathComponent
                effectiveWebBytes = Int64(input.rawData.count)
            }
        }
        guard readerFilename != nil || effectiveWebFilename != nil else {
            cleanupUnusedStagedFiles(in: input.dir, manifest: input.manifest, keptFilenames: [])
            return (nil, .failed)
        }

        cleanupUnusedStagedFiles(in: input.dir, manifest: input.manifest, keptFilenames: input.finalized.keptFilenames)
        let archived = ArchivedArticle(
            storyID: input.storyID, sourceURL: input.manifest.sourceURL, extractedTitle: header.title,
            byline: header.author, excerpt: header.subtitle, readerHTMLPath: readerFilename, webArchivePath: effectiveWebFilename,
            plainText: input.plainText, estimatedReadingMinutes: max(1, input.plainText.split(whereSeparator: \.isWhitespace).count / 220),
            byteSize: (readerFilename != nil ? Int64(readerData.count) : 0) + stagedKeptImageBytes(in: input.dir, filenames: input.finalized.keptFilenames) + effectiveWebBytes
        )
        let finalStatus: OfflineStatus = (readerFilename == nil && effectiveWebFilename != nil)
            ? .webArchiveOnly
            : (input.capture.filename != nil ? .webArchiveCached : .readerCached)
        return (archived, finalStatus)
    }
}

private struct StagedArticleFinalizeInput: Sendable {
    let rawData: Data
    let manifest: RawArticleManifest
    let storyID: Int
    let dir: URL
    let settings: DownloadSettings
    let allowOnlineWebArchive: Bool
}

private struct StagedArchiveWriteInput: Sendable {
    let rawData: Data
    let manifest: RawArticleManifest
    let storyID: Int
    let dir: URL
    let resolvedTitle: String
    let readability: ReadabilityExtraction?
    let finalized: FinalizedOfflineDOM
    let plainText: String
    let hasUsableReaderBody: Bool
    let capture: WebArchiveCaptureResult
    let settings: DownloadSettings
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
        var filenameByHash: [String: String] = [:]
        var heroFilename: String?
        var totalBytes: Int64 = 0

        await withTaskGroup(of: (StagedImageTask, DownloadedImageAsset?).self) { group in
            var iterator = tasks.makeIterator()
            for _ in 0..<4 {
                guard !Task.isCancelled, let next = iterator.next() else { break }
                group.addTask { (next, await self.downloadBestImage(candidates: next.candidates, storyID: storyID, stem: next.stem, settings: settings)) }
            }
            while let (task, asset) = await group.next() {
                if let asset {
                    if let existingFilename = filenameByHash[asset.contentHash] {
                        try? FileManager.default.removeItem(at: asset.fileURL)
                        filesByKey[task.canonicalKey] = existingFilename
                        filesByKey[Self.canonicalImageKey(for: asset.sourceURL)] = existingFilename
                        if task.isHero && heroFilename == nil { heroFilename = existingFilename }
                    } else {
                        let filename = asset.fileURL.lastPathComponent
                        filenameByHash[asset.contentHash] = filename
                        filesByKey[task.canonicalKey] = filename
                        filesByKey[Self.canonicalImageKey(for: asset.sourceURL)] = filename
                        totalBytes += asset.bytes
                        if task.isHero { heroFilename = filename }
                    }
                }
                if !Task.isCancelled, let next = iterator.next() {
                    group.addTask { (next, await self.downloadBestImage(candidates: next.candidates, storyID: storyID, stem: next.stem, settings: settings)) }
                }
            }
        }
        return StagedImageDownloadResult(heroFilename: heroFilename, filesByKey: filesByKey, totalBytes: totalBytes)
    }
}
