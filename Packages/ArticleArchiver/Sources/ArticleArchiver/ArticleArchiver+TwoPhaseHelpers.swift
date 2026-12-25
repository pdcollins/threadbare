import Foundation
import HNCore
import OfflineStorage
import SwiftSoup

struct StagedImageDownloadResult: Sendable {
    let heroFilename: String?
    let filesByKey: [String: String]
    let bytesByFilename: [String: Int64]
    let totalBytes: Int64
}

struct FinalizedOfflineDOM: Sendable {
    let cleanHTML: String
    let bodyText: String
    let keptFilenames: Set<String>
    let normalizedHeader: NormalizedEditorialHeader?
}

struct StagedImageTask: Sendable {
    let stem: String
    let canonicalKey: String
    let candidates: [URL]
    let isHero: Bool
}

extension ArticleArchiver {
    /// Runs 100% offline Apple Intelligence cleanup on an already-cached article (zero network calls)
    /// using the combined single-session editorial pass + heuristic image gating so articles
    /// downloaded earlier can be polished in Airplane Mode or in progressive Phase 2b.
    public func enhanceCachedArchiveOffline(
        _ archive: ArchivedArticle,
        filterImages: Bool = true
    ) async throws -> ArchivedArticle? {
        guard ArticleIntelligenceCleaner.availability.isAvailable,
              let readerPath = archive.readerHTMLPath else { return nil }
        let dir = try await fileStore.storyDirectory(for: archive.storyID)
        let htmlURL = dir.appendingPathComponent(readerPath)
        guard let rawHTML = try? String(contentsOf: htmlURL, encoding: .utf8) else { return nil }

        let doc = try SwiftSoup.parseBodyFragment(rawHTML)
        let initialText = (try? doc.body()?.text()) ?? archive.plainText
        let header = await ArticleIntelligenceCleaner.cleanArticleEditorial(
            in: doc,
            rawTitle: archive.extractedTitle,
            existingByline: archive.byline,
            existingExcerpt: archive.excerpt,
            bodyPlainText: initialText
        )
        guard !Task.isCancelled else { return nil }
        if filterImages { await Self.filterCachedImagesOffline(in: doc, directory: dir) }
        guard !Task.isCancelled else { return nil }

        let cleanedHTML = try doc.body()?.html() ?? rawHTML
        let cleanedText = try doc.body()?.text() ?? archive.plainText
        _ = try await fileStore.writeFile(Data(cleanedHTML.utf8), storyID: archive.storyID, filename: readerPath)

        let updatedBytes = Self.directoryDiskBytes(at: dir)
        return ArchivedArticle(
            storyID: archive.storyID, sourceURL: archive.sourceURL,
            extractedTitle: header.title, byline: header.author, excerpt: header.subtitle,
            readerHTMLPath: archive.readerHTMLPath, webArchivePath: archive.webArchivePath,
            pdfPath: archive.pdfPath, plainText: cleanedText,
            estimatedReadingMinutes: max(1, cleanedText.split(whereSeparator: \.isWhitespace).count / 220),
            byteSize: updatedBytes > 0 ? updatedBytes : archive.byteSize,
            archivedAt: archive.archivedAt, lastAccessedAt: .now
        )
    }

    private static func filterCachedImagesOffline(in doc: Document, directory: URL) async {
        let resolvedDir = directory.resolvingSymlinksInPath().standardized
        let dirPrefix = resolvedDir.path.hasSuffix("/") ? resolvedDir.path : resolvedDir.path + "/"
        let images = Array((try? doc.select("img").array().prefix(8)) ?? [])
        for img in images {
            guard !Task.isCancelled else { return }
            guard let src = try? img.attr("src"), !src.isEmpty else { continue }
            let fileURL = resolvedDir.appendingPathComponent(src).standardized
            guard fileURL.path.hasPrefix(dirPrefix),
                  FileManager.default.fileExists(atPath: fileURL.path),
                  fileURL.resolvingSymlinksInPath().standardized.path.hasPrefix(dirPrefix) else { continue }
            let existingAlt = try? img.attr("alt")
            guard ArticleIntelligenceCleaner.shouldClassifyImageWithModel(
                at: fileURL,
                existingAlt: existingAlt,
                hasCaption: imageHasCaption(img)
            ) else { continue }
            let verdict = await ArticleIntelligenceCleaner.classifyAndDescribeImage(
                at: fileURL,
                existingAlt: existingAlt
            )
            if !verdict.keepAsEditorialImage {
                try? FileManager.default.removeItem(at: fileURL)
                try? img.remove()
            } else if let alt = verdict.altText, !alt.isEmpty {
                _ = try? img.attr("alt", alt)
            }
        }
    }

    static func imageHasCaption(_ img: Element) -> Bool {
        var current = img.parent()
        for _ in 0..<2 {
            guard let parent = current else { break }
            if parent.tagName().lowercased() == "figure",
               let caption = try? parent.select("figcaption").first()?.text(),
               !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            current = parent.parent()
        }
        return false
    }

    private static func directoryDiskBytes(at directory: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            total += Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    static func extractImageDownloadTasks(from html: String, baseURL: URL) -> [StagedImageTask] {
        guard let doc = try? SwiftSoup.parse(html, baseURL.absoluteString) else { return [] }
        let heroURL = extractHeroImageURL(from: doc, baseURL: baseURL)
        return extractImageDownloadTasks(from: doc, baseURL: baseURL, heroURL: heroURL)
    }

    /// Extracts image download tasks from an already-parsed document (mutating `doc` to strip chrome).
    static func extractImageDownloadTasks(
        from doc: Document,
        baseURL: URL,
        heroURL: URL?
    ) -> [StagedImageTask] {
        _ = try? doc.select("nav, aside, header, footer, [id*=sidebar], [role=complementary]").remove()
        ArticleHTMLSanitizer.removeChromeByClassTokens(in: doc, keywords: ["sidebar", "widget", "related", "teaser-feed"])
        let matchedContainers = (try? doc.select("article, .mdx-content, #content, .entry-content, .post-content, [itemprop=articleBody], main, [role=main]").array()) ?? []
        let rawImages: [Element] = (matchedContainers.count == 1 ? (try? matchedContainers[0].select("img").array()) : (try? doc.body()?.select("img").array())) ?? []
        let imgElements = Array(rawImages.prefix(120))
        let resolved: [ObjectIdentifier: [URL]] = Dictionary(
            uniqueKeysWithValues: imgElements.map { (ObjectIdentifier($0), resolveFullResImageCandidates(for: $0, baseURL: baseURL)) }
        )
        let repeatedKeys = detectRepeatedImageKeys(in: imgElements, resolved: resolved)

        var seenKeys = Set<String>()
        var tasks: [StagedImageTask] = []
        if let heroURL {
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

    // swiftlint:disable:next function_parameter_count
    static func finalizeOfflineDOM(
        contentHTML: String,
        manifest: RawArticleManifest,
        articleTitle: String,
        readability: ReadabilityExtraction?,
        directory: URL,
        settings: DownloadSettings,
        runIntelligenceCleaning: Bool
    ) async throws -> FinalizedOfflineDOM {
        let doc = try SwiftSoup.parse(contentHTML, manifest.sourceURL.absoluteString)
        let resolved = stripRepeatedImagesAndPrepareDOM(in: doc, baseURL: manifest.sourceURL)
        try ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: articleTitle)

        let normalizedHeader = await runInlineEditorialIntelligenceIfNeeded(
            in: doc,
            manifest: manifest,
            articleTitle: articleTitle,
            readability: readability,
            enabled: runIntelligenceCleaning
        )
        let attachedImages = Array((try? doc.select("img").array().prefix(60)) ?? [])
        var keptFilenames = await linkOfflineImages(
            attachedImages,
            resolved: resolved,
            manifest: manifest,
            directory: directory,
            filterWithIntelligence: runIntelligenceCleaning && settings.enableIntelligenceImageFiltering
        )
        keptFilenames.formUnion(materializeLocalVideoSlots(
            in: doc,
            videoFilesByURL: manifest.videoFilesByURL ?? [:],
            posterFilesByURL: manifest.videoPosterFilesByURL ?? [:],
            directory: directory
        ))
        if let heroFile = manifest.heroImageFilename,
           !keptFilenames.contains(heroFile),
           FileManager.default.fileExists(atPath: directory.appendingPathComponent(heroFile).path) {
            keptFilenames.insert(heroFile)
            try doc.body()?.prepend("<figure class=\"tb-hero\"><img src=\"\(heroFile)\" alt=\"\" /></figure>")
        }
        return FinalizedOfflineDOM(
            cleanHTML: try doc.body()?.html() ?? contentHTML,
            bodyText: try doc.body()?.text() ?? "",
            keptFilenames: keptFilenames,
            normalizedHeader: normalizedHeader
        )
    }

    private static func stripRepeatedImagesAndPrepareDOM(in doc: Document, baseURL: URL) -> [ObjectIdentifier: [URL]] {
        let images = Array(((try? doc.select("img").array()) ?? []).prefix(60))
        let resolved: [ObjectIdentifier: [URL]] = Dictionary(
            uniqueKeysWithValues: images.map { (ObjectIdentifier($0), resolveFullResImageCandidates(for: $0, baseURL: baseURL)) }
        )
        let repeatedKeys = detectRepeatedImageKeys(in: images, resolved: resolved)
        for img in images {
            if let first = resolved[ObjectIdentifier(img)]?.first, repeatedKeys.contains(canonicalImageKey(for: first)) {
                try? img.remove()
            }
        }
        _ = try? doc.select("picture source").remove()
        Self.resolveRelativeAnchors(in: doc, baseURL: baseURL)
        return resolved
    }

    private static func runInlineEditorialIntelligenceIfNeeded(
        in doc: Document,
        manifest: RawArticleManifest,
        articleTitle: String,
        readability: ReadabilityExtraction?,
        enabled: Bool
    ) async -> NormalizedEditorialHeader? {
        guard enabled else { return nil }
        let preText = readability?.textContent.isEmpty == false ? readability!.textContent : ((try? doc.body()?.text()) ?? "")
        if manifest.skipReadability == true {
            await ArticleIntelligenceCleaner.pruneJunkBlocks(in: doc)
            return nil
        }
        return await ArticleIntelligenceCleaner.cleanArticleEditorial(
            in: doc,
            rawTitle: articleTitle,
            existingByline: readability?.byline,
            existingExcerpt: readability?.excerpt,
            bodyPlainText: preText
        )
    }

    static func linkOfflineImages(
        _ images: [Element],
        resolved: [ObjectIdentifier: [URL]],
        manifest: RawArticleManifest,
        directory: URL,
        filterWithIntelligence: Bool
    ) async -> Set<String> {
        var keptFilenames = Set<String>()
        var classifiedCount = 0
        for img in images {
            let candidates = resolved[ObjectIdentifier(img)]
                ?? resolveFullResImageCandidates(for: img, baseURL: manifest.sourceURL)
            let matchedFile = candidates.compactMap { manifest.imageFilesByCanonicalKey[Self.canonicalImageKey(for: $0)] }.first
            guard let filename = matchedFile, keptFilenames.insert(filename).inserted else {
                try? img.remove()
                continue
            }
            if filterWithIntelligence, classifiedCount < 8 {
                let imageURL = directory.appendingPathComponent(filename)
                let existingAlt = try? img.attr("alt")
                if ArticleIntelligenceCleaner.shouldClassifyImageWithModel(
                    at: imageURL,
                    existingAlt: existingAlt,
                    hasCaption: imageHasCaption(img)
                ) {
                    classifiedCount += 1
                    let verdict = await ArticleIntelligenceCleaner.classifyAndDescribeImage(
                        at: imageURL,
                        existingAlt: existingAlt
                    )
                    if !verdict.keepAsEditorialImage {
                        keptFilenames.remove(filename)
                        try? img.remove()
                        continue
                    }
                    if let alt = verdict.altText, !alt.isEmpty { _ = try? img.attr("alt", alt) }
                }
            }
            _ = try? img.attr("src", filename)
            _ = try? img.removeAttr("srcset")
            _ = try? img.removeAttr("sizes")
            _ = try? img.removeAttr("loading")
        }
        return keptFilenames
    }

    nonisolated static func cleanupUnusedStagedFiles(
        in dir: URL,
        manifest: RawArticleManifest,
        keptFilenames: Set<String>,
        movedRawHTML: Bool = false
    ) {
        let fileManager = FileManager.default
        if !movedRawHTML {
            try? fileManager.removeItem(at: dir.appendingPathComponent(manifest.rawHTMLFilename))
        }
        try? fileManager.removeItem(at: dir.appendingPathComponent(Self.rawManifestFilename))
        var allStaged = Set(manifest.imageFilesByCanonicalKey.values)
        if let videos = manifest.videoFilesByURL?.values { allStaged.formUnion(videos) }
        if let posters = manifest.videoPosterFilesByURL?.values { allStaged.formUnion(posters) }
        if let hero = manifest.heroImageFilename { allStaged.insert(hero) }
        for unused in allStaged.subtracting(keptFilenames) {
            try? fileManager.removeItem(at: dir.appendingPathComponent(unused))
        }
    }

    nonisolated static func stagedKeptImageBytes(
        in dir: URL,
        filenames: Set<String>,
        cachedBytesByFilename: [String: Int64]? = nil
    ) -> Int64 {
        filenames.reduce(Int64(0)) { partial, name in
            if let cached = cachedBytesByFilename?[name] {
                return partial + cached
            }
            let size = (try? dir.appendingPathComponent(name).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return partial + Int64(size)
        }
    }

    static func resolveRelativeAnchors(in doc: Document, baseURL: URL) {
        let anchors = (try? doc.select("a[href]").array()) ?? []
        for anchor in anchors {
            let raw = ((try? anchor.attr("href")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty, !raw.hasPrefix("#") else { continue }
            if let resolved = URL(string: raw, relativeTo: baseURL)?.absoluteURL,
               let scheme = resolved.scheme?.lowercased(),
               scheme == "http" || scheme == "https" || scheme == "mailto" {
                _ = try? anchor.attr("href", resolved.absoluteString)
            }
        }
    }
}
