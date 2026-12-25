import Foundation
import HNCore
import OfflineStorage
import SwiftSoup

private struct StagedArticleFinalizeInput: Sendable {
    let rawData: Data
    let manifest: RawArticleManifest
    let storyID: Int
    let dir: URL
    let fileStore: ArchiveFileStore
    let settings: DownloadSettings
    let allowOnlineWebArchive: Bool
    let deferUpgrades: Bool
}

private struct StagedArchiveWriteInput: Sendable {
    let rawData: Data
    let manifest: RawArticleManifest
    let storyID: Int
    let dir: URL
    let fileStore: ArchiveFileStore
    let resolvedTitle: String
    let readability: ReadabilityExtraction?
    let finalized: FinalizedOfflineDOM
    let plainText: String
    let hasUsableReaderBody: Bool
    let capture: WebArchiveCaptureResult
    let needsWebArchiveUpgrade: Bool
    let needsIntelligencePolish: Bool
    let settings: DownloadSettings
}

extension ArticleArchiver {
    // swiftlint:disable:next function_parameter_count
    nonisolated static func performProcessStagedOffActor(
        storyID: Int,
        fileStore: ArchiveFileStore,
        settings: DownloadSettings,
        preloadedManifest: RawArticleManifest?,
        allowOnlineWebArchive: Bool,
        deferUpgrades: Bool
    ) async throws -> StagedProcessingResult {
        guard !Task.isCancelled else { return StagedProcessingResult(archive: nil, status: .stagedPendingProcessing) }
        await fileStore.beginProtecting(storyID: storyID)
        defer { Task { await fileStore.endProtecting(storyID: storyID) } }

        let resolvedManifest: RawArticleManifest?
        if let preloadedManifest {
            resolvedManifest = preloadedManifest
        } else {
            resolvedManifest = await loadStagedManifestOffActor(storyID: storyID, fileStore: fileStore)
        }
        guard let manifest = resolvedManifest else {
            if let dir = try? await fileStore.storyDirectory(for: storyID) {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(Self.rawManifestFilename))
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(Self.rawHTMLFilename))
            }
            return StagedProcessingResult(archive: nil, status: .failed)
        }
        let dir = try await fileStore.storyDirectory(for: storyID)
        guard let rawData = try? Data(contentsOf: dir.appendingPathComponent(manifest.rawHTMLFilename)) else {
            cleanupUnusedStagedFiles(in: dir, manifest: manifest, keptFilenames: [])
            return StagedProcessingResult(archive: nil, status: .failed)
        }
        return try await finalizeStagedArticlePayload(
            StagedArticleFinalizeInput(
                rawData: rawData, manifest: manifest, storyID: storyID, dir: dir,
                fileStore: fileStore, settings: settings,
                allowOnlineWebArchive: allowOnlineWebArchive, deferUpgrades: deferUpgrades
            )
        )
    }

    private nonisolated static func finalizeStagedArticlePayload(
        _ input: StagedArticleFinalizeInput
    ) async throws -> StagedProcessingResult {
        let html = String(bytes: input.rawData, encoding: .utf8) ?? String(bytes: input.rawData, encoding: .isoLatin1) ?? ""
        let preserveVideos = input.settings.enableOfflineVideoDownloads || !(input.manifest.videoFilesByURL ?? [:]).isEmpty
        let readabilityResult: ReadabilityExtraction? = input.manifest.skipReadability == true
            ? nil
            : (try? await extractWithReadabilityStatic(html: html, baseURL: input.manifest.sourceURL, preserveDirectVideos: preserveVideos))
        guard !Task.isCancelled else { return StagedProcessingResult(archive: nil, status: .stagedPendingProcessing) }

        let resolvedTitle = readabilityResult?.title?.isEmpty == false ? readabilityResult!.title! : input.manifest.fallbackTitle
        let baseHTML = input.manifest.skipReadability == true
            ? html
            : (readabilityResult?.contentHTML ?? ArticleHTMLPreprocessor.prepareForReadability(
                html: html, baseURL: input.manifest.sourceURL, preserveDirectVideos: preserveVideos
            ))

        let finalized = try await finalizeOfflineDOM(
            contentHTML: baseHTML, manifest: input.manifest, articleTitle: resolvedTitle,
            readability: readabilityResult, directory: input.dir, settings: input.settings,
            runIntelligenceCleaning: input.settings.enableOnDeviceIntelligenceCleaning && !input.deferUpgrades
        )
        guard !Task.isCancelled else { return StagedProcessingResult(archive: nil, status: .stagedPendingProcessing) }

        let plainText = readabilityResult?.textContent.isEmpty == false ? readabilityResult!.textContent : finalized.bodyText
        let hasUsableReaderBody = finalized.bodyText.trimmingCharacters(in: .whitespacesAndNewlines).count >= 20
            || finalized.cleanHTML.contains("<img") || finalized.cleanHTML.contains("<video")
        let (capture, deferredWeb) = await resolveWebArchiveCapture(input: input, plainText: plainText)
        guard !Task.isCancelled else { return StagedProcessingResult(archive: nil, status: .stagedPendingProcessing) }

        let canSaveWebFallback = input.manifest.skipReadability != true && input.rawData.count >= 64
        guard hasUsableReaderBody || capture.filename != nil || canSaveWebFallback else {
            cleanupUnusedStagedFiles(in: input.dir, manifest: input.manifest, keptFilenames: [])
            return StagedProcessingResult(archive: nil, status: .failed)
        }
        let deferredAI = input.deferUpgrades
            && input.settings.enableOnDeviceIntelligenceCleaning
            && ArticleIntelligenceCleaner.availability.isAvailable
            && hasUsableReaderBody
        return try await persistFinalizedStagedArchive(
            StagedArchiveWriteInput(
                rawData: input.rawData, manifest: input.manifest, storyID: input.storyID, dir: input.dir,
                fileStore: input.fileStore, resolvedTitle: resolvedTitle, readability: readabilityResult,
                finalized: finalized, plainText: plainText, hasUsableReaderBody: hasUsableReaderBody,
                capture: capture, needsWebArchiveUpgrade: deferredWeb, needsIntelligencePolish: deferredAI,
                settings: input.settings
            )
        )
    }

    private nonisolated static func resolveWebArchiveCapture(
        input: StagedArticleFinalizeInput,
        plainText: String
    ) async -> (WebArchiveCaptureResult, Bool) {
        let wantsWebArchive = input.allowOnlineWebArchive
            && input.manifest.skipReadability != true
            && (input.settings.archiveMode == .fullWebArchive || plainText.trimmingCharacters(in: .whitespacesAndNewlines).count < 120)
        guard wantsWebArchive else {
            return (WebArchiveCaptureResult(filename: nil, bytes: 0, status: .readerCached), false)
        }
        if input.deferUpgrades {
            return (WebArchiveCaptureResult(filename: nil, bytes: 0, status: .readerCached), true)
        }
        let capture = await captureWebArchiveStatic(
            url: input.manifest.sourceURL, storyID: input.storyID, fileStore: input.fileStore, settings: input.settings
        )
        return (capture, false)
    }

    private nonisolated static func persistFinalizedStagedArchive(
        _ input: StagedArchiveWriteInput
    ) async throws -> StagedProcessingResult {
        let header = resolvedEditorialHeader(for: input)
        guard !Task.isCancelled else { return StagedProcessingResult(archive: nil, status: .stagedPendingProcessing) }

        let readerData = Data(input.finalized.cleanHTML.utf8)
        let readerFilename: String? = input.hasUsableReaderBody
            ? (try await input.fileStore.writeFile(readerData, storyID: input.storyID, filename: "reader.html")).lastPathComponent : nil

        let webFallback = await resolveEffectiveWebFile(for: input)
        guard readerFilename != nil || webFallback.filename != nil else {
            cleanupUnusedStagedFiles(in: input.dir, manifest: input.manifest, keptFilenames: [], movedRawHTML: webFallback.movedRawHTML)
            return StagedProcessingResult(archive: nil, status: .failed)
        }

        cleanupUnusedStagedFiles(
            in: input.dir, manifest: input.manifest, keptFilenames: input.finalized.keptFilenames, movedRawHTML: webFallback.movedRawHTML
        )
        let keptImageBytes = stagedKeptImageBytes(
            in: input.dir, filenames: input.finalized.keptFilenames, cachedBytesByFilename: input.manifest.imageBytesByFilename
        )
        let archived = ArchivedArticle(
            storyID: input.storyID, sourceURL: input.manifest.sourceURL, extractedTitle: header.title,
            byline: header.author, excerpt: header.subtitle, readerHTMLPath: readerFilename, webArchivePath: webFallback.filename,
            plainText: input.plainText, estimatedReadingMinutes: max(1, input.plainText.split(whereSeparator: \.isWhitespace).count / 220),
            byteSize: (readerFilename != nil ? Int64(readerData.count) : 0) + keptImageBytes + webFallback.bytes
        )
        let finalStatus: OfflineStatus = (readerFilename == nil && webFallback.filename != nil)
            ? .webArchiveOnly
            : (input.capture.filename != nil ? .webArchiveCached : .readerCached)
        return StagedProcessingResult(
            archive: archived, status: finalStatus,
            needsWebArchiveUpgrade: input.needsWebArchiveUpgrade, needsIntelligencePolish: input.needsIntelligencePolish
        )
    }

    private nonisolated static func resolvedEditorialHeader(for input: StagedArchiveWriteInput) -> NormalizedEditorialHeader {
        if input.manifest.skipReadability == true {
            return NormalizedEditorialHeader(title: input.resolvedTitle, subtitle: input.manifest.presetExcerpt, author: input.manifest.presetByline)
        }
        if let aiHeader = input.finalized.normalizedHeader { return aiHeader }
        return NormalizedEditorialHeader(title: input.resolvedTitle, subtitle: input.readability?.excerpt, author: input.readability?.byline)
    }

    private struct EffectiveWebFile: Sendable {
        let filename: String?
        let bytes: Int64
        let movedRawHTML: Bool
    }

    private nonisolated static func resolveEffectiveWebFile(
        for input: StagedArchiveWriteInput
    ) async -> EffectiveWebFile {
        if let filename = input.capture.filename {
            return EffectiveWebFile(filename: filename, bytes: input.capture.bytes, movedRawHTML: false)
        }
        guard input.manifest.skipReadability != true, input.rawData.count >= 64 else {
            return EffectiveWebFile(filename: nil, bytes: 0, movedRawHTML: false)
        }
        if let fallbackURL = try? await input.fileStore.moveFile(
            storyID: input.storyID, from: input.manifest.rawHTMLFilename, to: "web_fallback.html"
        ) {
            return EffectiveWebFile(filename: fallbackURL.lastPathComponent, bytes: Int64(input.rawData.count), movedRawHTML: true)
        }
        if let fallbackURL = try? await input.fileStore.writeFile(
            input.rawData, storyID: input.storyID, filename: "web_fallback.html"
        ) {
            return EffectiveWebFile(filename: fallbackURL.lastPathComponent, bytes: Int64(input.rawData.count), movedRawHTML: false)
        }
        return EffectiveWebFile(filename: nil, bytes: 0, movedRawHTML: false)
    }

    @MainActor
    private static func extractWithReadabilityStatic(
        html: String,
        baseURL: URL,
        preserveDirectVideos: Bool
    ) async throws -> ReadabilityExtraction? {
        let bridge = ReadabilityBridge.shared
        guard bridge.isAvailable else { return nil }
        return try await bridge.extract(html: html, baseURL: baseURL, preserveDirectVideos: preserveDirectVideos)
    }

    private nonisolated static func captureWebArchiveStatic(
        url: URL,
        storyID: Int,
        fileStore: ArchiveFileStore,
        settings: DownloadSettings
    ) async -> WebArchiveCaptureResult {
        guard let archiveData = try? await WebArchiveCaptureHost.shared.capture(
            url: url,
            stripTrackers: settings.stripTrackersBeforeArchive,
            allowsExpensiveNetworkAccess: !settings.wifiOnly,
            allowsConstrainedNetworkAccess: !settings.respectLowDataMode
        ), let waURL = try? await fileStore.writeFile(archiveData, storyID: storyID, filename: "page.webarchive") else {
            return WebArchiveCaptureResult(filename: nil, bytes: 0, status: .readerCached)
        }
        return WebArchiveCaptureResult(filename: waURL.lastPathComponent, bytes: Int64(archiveData.count), status: .webArchiveCached)
    }
}
