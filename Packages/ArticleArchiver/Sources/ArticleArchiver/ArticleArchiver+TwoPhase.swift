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
    public let imageBytesByFilename: [String: Int64]?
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
        imageBytesByFilename: [String: Int64]? = nil,
        videoFilesByURL: [String: String]? = nil, videoPosterFilesByURL: [String: String]? = nil,
        downloadedBytes: Int64, fetchedAt: Date,
        presetByline: String? = nil, presetExcerpt: String? = nil, skipReadability: Bool? = nil
    ) {
        self.storyID = storyID; self.sourceURL = sourceURL; self.fallbackTitle = fallbackTitle
        self.rawHTMLFilename = rawHTMLFilename; self.heroImageFilename = heroImageFilename
        self.imageFilesByCanonicalKey = imageFilesByCanonicalKey
        self.imageBytesByFilename = imageBytesByFilename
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

public struct StagedProcessingResult: Sendable {
    public let archive: ArchivedArticle?
    public let status: OfflineStatus
    public let needsWebArchiveUpgrade: Bool
    public let needsIntelligencePolish: Bool

    public init(
        archive: ArchivedArticle?,
        status: OfflineStatus,
        needsWebArchiveUpgrade: Bool = false,
        needsIntelligencePolish: Bool = false
    ) {
        self.archive = archive
        self.status = status
        self.needsWebArchiveUpgrade = needsWebArchiveUpgrade
        self.needsIntelligencePolish = needsIntelligencePolish
    }
}

public struct WebArchiveUpgradeResult: Sendable {
    public let webArchivePath: String
    public let byteSizeDelta: Int64
    public let status: OfflineStatus
}

extension ArticleArchiver {
    public static let rawManifestFilename = "raw_manifest.json"
    public static let rawHTMLFilename = "raw.html"

    nonisolated public func hasStagedRawPayload(storyID: Int) -> Bool {
        let dir = fileStore.storyDirectoryURL(for: storyID)
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent(Self.rawManifestFilename).path)
    }

    public func loadStagedManifest(storyID: Int) async -> RawArticleManifest? {
        await Self.loadStagedManifestOffActor(storyID: storyID, fileStore: fileStore)
    }

    nonisolated static func loadStagedManifestOffActor(
        storyID: Int,
        fileStore: ArchiveFileStore
    ) async -> RawArticleManifest? {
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
    /// Specialized payloads (`skipReadability == true`) finalize immediately without needing `WKWebView`.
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
            return try await finalizeStructuredPayloadImmediately(specialized, originalURL: url, storyID: storyID, settings: settings)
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

    /// **Phase 2 (100% Offline Processing):** Runs Readability.js, HTML sanitization, and image linking
    /// entirely from disk with zero network required.
    /// Deduplicates concurrent calls per `storyID` so background-resume and user-tap never race on disk.
    public func processStagedArticleOffline(
        storyID: Int,
        settings: DownloadSettings,
        allowOnlineWebArchive: Bool = false
    ) async throws -> (ArchivedArticle?, OfflineStatus) {
        let result = try await processStagedArticleFastOffline(
            storyID: storyID,
            settings: settings,
            preloadedManifest: nil,
            allowOnlineWebArchive: allowOnlineWebArchive,
            deferUpgrades: false
        )
        return (result.archive, result.status)
    }

    /// Pipelined off-actor Phase 2a processor: runs CPU/SwiftSoup/file I/O outside the `ArticleArchiver`
    /// actor so multiple staged stories can overlap across SwiftSoup, WebKit (`ReadabilityBridge`), and
    /// disk I/O, optionally deferring network-bound WebArchive capture & Apple Intelligence polish to Phase 2b.
    public func processStagedArticleFastOffline(
        storyID: Int,
        settings: DownloadSettings,
        preloadedManifest: RawArticleManifest? = nil,
        allowOnlineWebArchive: Bool = false,
        deferUpgrades: Bool = true
    ) async throws -> StagedProcessingResult {
        let task: Task<StagedProcessingResult, Error>
        if var existing = inFlightProcessing[storyID] {
            existing.waiters += 1
            inFlightProcessing[storyID] = existing
            task = existing.task
        } else {
            let store = fileStore
            let created = Task.detached(priority: .utility) {
                try await Self.performProcessStagedOffActor(
                    storyID: storyID,
                    fileStore: store,
                    settings: settings,
                    preloadedManifest: preloadedManifest,
                    allowOnlineWebArchive: allowOnlineWebArchive,
                    deferUpgrades: deferUpgrades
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

    /// **Phase 2b (Deferred Online Upgrade):** Captures a live `.webarchive` via the pooled
    /// `WebArchiveCaptureHost` without blocking Clean Reader availability, then removes `web_fallback.html`.
    public nonisolated func upgradeArchiveWithWebArchive(
        storyID: Int,
        sourceURL: URL,
        currentWebPath: String?,
        hasReaderHTML: Bool,
        settings: DownloadSettings
    ) async -> WebArchiveUpgradeResult? {
        guard !Task.isCancelled else { return nil }
        await fileStore.beginProtecting(storyID: storyID)
        defer { Task { await fileStore.endProtecting(storyID: storyID) } }
        guard let archiveData = try? await WebArchiveCaptureHost.shared.capture(
            url: sourceURL,
            stripTrackers: settings.stripTrackersBeforeArchive,
            allowsExpensiveNetworkAccess: !settings.wifiOnly,
            allowsConstrainedNetworkAccess: !settings.respectLowDataMode
        ), !Task.isCancelled,
              let waURL = try? await fileStore.writeFile(archiveData, storyID: storyID, filename: "page.webarchive") else {
            return nil
        }

        var oldFallbackBytes: Int64 = 0
        if let currentWebPath, currentWebPath != waURL.lastPathComponent,
           let dir = try? await fileStore.storyDirectory(for: storyID) {
            let oldURL = dir.appendingPathComponent(currentWebPath)
            oldFallbackBytes = Int64((try? oldURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            try? FileManager.default.removeItem(at: oldURL)
        }
        let delta = Int64(archiveData.count) - oldFallbackBytes
        let status: OfflineStatus = hasReaderHTML ? .webArchiveCached : .webArchiveOnly
        return WebArchiveUpgradeResult(webArchivePath: waURL.lastPathComponent, byteSizeDelta: delta, status: status)
    }

    private func releaseProcessingWaiter(
        storyID: Int,
        task: Task<StagedProcessingResult, Error>,
        cancelIfLast: Bool
    ) {
        guard var current = inFlightProcessing[storyID], current.task == task else { return }
        if cancelIfLast {
            if current.waiters <= 1 { current.task.cancel() }
            return
        }
        current.waiters -= 1
        if current.waiters <= 0 {
            inFlightProcessing.removeValue(forKey: storyID)
        } else {
            inFlightProcessing[storyID] = current
        }
    }
}

private extension ArticleArchiver {
    /// Finalizes `skipReadability == true` specialized payloads (GitHub README, Claude/ChatGPT chats,
    /// X/Bluesky threads, YouTube cards) right inside Phase 1 since they need zero `WKWebView` work.
    func finalizeStructuredPayloadImmediately(
        _ input: StructuredArchivePayload,
        originalURL: URL,
        storyID: Int,
        settings: DownloadSettings
    ) async throws -> RawFetchOutcome {
        let parsedDoc = try? SwiftSoup.parse(input.html, input.baseURL.absoluteString)
        let videoTargets = parsedDoc.map { Self.extractDirectVideoTargets(from: $0, baseURL: input.baseURL) } ?? []
        let imageTasks = parsedDoc.map { Self.extractImageDownloadTasks(from: $0, baseURL: input.baseURL, heroURL: nil) } ?? []
        let stagedImages = await downloadStagedImages(tasks: imageTasks, storyID: storyID, settings: settings)
        let stagedVideos = await downloadStagedVideos(targets: videoTargets, storyID: storyID, settings: settings)

        let dir = try await fileStore.storyDirectory(for: storyID)
        let manifest = RawArticleManifest(
            storyID: storyID, sourceURL: originalURL, fallbackTitle: input.title,
            rawHTMLFilename: Self.rawHTMLFilename, heroImageFilename: nil,
            imageFilesByCanonicalKey: stagedImages.filesByKey,
            imageBytesByFilename: stagedImages.bytesByFilename,
            videoFilesByURL: stagedVideos.videoFilesByURL.isEmpty ? nil : stagedVideos.videoFilesByURL,
            videoPosterFilesByURL: stagedVideos.posterFilesByURL.isEmpty ? nil : stagedVideos.posterFilesByURL,
            downloadedBytes: Int64(input.html.utf8.count) + stagedImages.totalBytes + stagedVideos.totalBytes, fetchedAt: .now,
            presetByline: input.byline, presetExcerpt: input.excerpt, skipReadability: true
        )
        let finalized = try await Self.finalizeOfflineDOM(
            contentHTML: input.html,
            manifest: manifest,
            articleTitle: input.title,
            readability: nil,
            directory: dir,
            settings: settings,
            runIntelligenceCleaning: false
        )
        let readerData = Data(finalized.cleanHTML.utf8)
        let readerURL = try await fileStore.writeFile(readerData, storyID: storyID, filename: "reader.html")
        Self.cleanupUnusedStagedFiles(in: dir, manifest: manifest, keptFilenames: finalized.keptFilenames, movedRawHTML: true)
        let effectiveText = finalized.bodyText.count > input.plainText.count ? finalized.bodyText : input.plainText
        let keptImageBytes = Self.stagedKeptImageBytes(
            in: dir, filenames: finalized.keptFilenames, cachedBytesByFilename: stagedImages.bytesByFilename
        )
        let archived = ArchivedArticle(
            storyID: storyID, sourceURL: originalURL, extractedTitle: input.title,
            byline: input.byline, excerpt: input.excerpt,
            readerHTMLPath: readerURL.lastPathComponent, webArchivePath: nil,
            plainText: effectiveText,
            estimatedReadingMinutes: max(1, effectiveText.split(whereSeparator: \.isWhitespace).count / 220),
            byteSize: Int64(readerData.count) + keptImageBytes
        )
        return .immediateArchive(archived, .readerCached)
    }

    func stageRawHTMLPayload(
        data: Data, url: URL, storyID: Int, fallbackTitle: String, settings: DownloadSettings
    ) async throws -> RawFetchOutcome {
        let html = String(bytes: data, encoding: .utf8) ?? String(bytes: data, encoding: .isoLatin1) ?? ""
        if Self.looksLikeAntiBotChallenge(html) { return .unavailable(.commentsOnlyPaywalled) }

        _ = try await fileStore.writeFile(data, storyID: storyID, filename: Self.rawHTMLFilename)
        // Parse raw HTML ONCE in Phase 1 to extract hero meta, video targets, and image tasks.
        let parsedDoc = try? SwiftSoup.parse(html, url.absoluteString)
        let heroURL = parsedDoc.flatMap { Self.extractHeroImageURL(from: $0, baseURL: url) }
        let videoTargets = (settings.enableOfflineVideoDownloads && parsedDoc != nil)
            ? Self.extractDirectVideoTargets(from: parsedDoc!, baseURL: url)
            : []
        let imageTasks = parsedDoc.map { Self.extractImageDownloadTasks(from: $0, baseURL: url, heroURL: heroURL) } ?? []

        let stagedImages = await downloadStagedImages(tasks: imageTasks, storyID: storyID, settings: settings)
        let stagedVideos = await downloadStagedVideos(targets: videoTargets, storyID: storyID, settings: settings)
        let manifest = RawArticleManifest(
            storyID: storyID, sourceURL: url, fallbackTitle: fallbackTitle,
            rawHTMLFilename: Self.rawHTMLFilename, heroImageFilename: stagedImages.heroFilename,
            imageFilesByCanonicalKey: stagedImages.filesByKey,
            imageBytesByFilename: stagedImages.bytesByFilename,
            videoFilesByURL: stagedVideos.videoFilesByURL.isEmpty ? nil : stagedVideos.videoFilesByURL,
            videoPosterFilesByURL: stagedVideos.posterFilesByURL.isEmpty ? nil : stagedVideos.posterFilesByURL,
            downloadedBytes: Int64(data.count) + stagedImages.totalBytes + stagedVideos.totalBytes, fetchedAt: .now
        )
        let manifestData = try JSONEncoder().encode(manifest)
        _ = try await fileStore.writeFile(manifestData, storyID: storyID, filename: Self.rawManifestFilename)
        return .stagedHTML(manifest)
    }

    func downloadStagedImages(
        tasks: [StagedImageTask],
        storyID: Int,
        settings: DownloadSettings
    ) async -> StagedImageDownloadResult {
        guard !tasks.isEmpty else {
            return StagedImageDownloadResult(heroFilename: nil, filesByKey: [:], bytesByFilename: [:], totalBytes: 0)
        }

        var filesByKey: [String: String] = [:]
        var bytesByFilename: [String: Int64] = [:]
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
                        bytesByFilename[filename] = asset.bytes
                        totalBytes += asset.bytes
                        if task.isHero { heroFilename = filename }
                    }
                }
                if !Task.isCancelled, let next = iterator.next() {
                    group.addTask { (next, await self.downloadBestImage(candidates: next.candidates, storyID: storyID, stem: next.stem, settings: settings)) }
                }
            }
        }
        return StagedImageDownloadResult(
            heroFilename: heroFilename, filesByKey: filesByKey, bytesByFilename: bytesByFilename, totalBytes: totalBytes
        )
    }
}
