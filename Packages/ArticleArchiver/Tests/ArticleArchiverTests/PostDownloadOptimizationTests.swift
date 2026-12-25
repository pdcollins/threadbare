@testable import ArticleArchiver
import CoreGraphics
import Foundation
import HNCore
import ImageIO
import OfflineStorage
import os
import Testing
import UniformTypeIdentifiers

extension WebKitArchiverTests {
    @Test func fastOfflineProcessingDefersUpgradesAndRenamesRawHTMLToWebFallback() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("ThreadbareFastPhase2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let fileStore = try ArchiveFileStore(baseDirectory: tempBase)
        let archiver = ArticleArchiver(fileStore: fileStore)
        let storyID = 888_001

        let rawHTML = """
        <!doctype html><html><head><title>Fast Pipeline Deep Dive</title></head><body>
        <article><h1>Fast Pipeline Deep Dive</h1>
        <p>Separating pure offline Clean Reader extraction from live WebArchive capture makes bulk Flight Packs ready almost immediately.</p>
        <figure><img src="https://cdn.example.com/diagram.jpg" alt="Architecture diagram" /></figure>
        <p>Once every post is readable and indexed in FTS5, deferred upgrades can enhance WebArchive views quietly in the background.</p>
        </article></body></html>
        """
        _ = try await fileStore.writeFile(Data(rawHTML.utf8), storyID: storyID, filename: ArticleArchiver.rawHTMLFilename)
        _ = try await fileStore.writeFile(Data([0xFF, 0xD8, 0xFF, 0xD9]), storyID: storyID, filename: "img_0.jpg")
        let imgKey = ArticleArchiver.canonicalImageKey(for: URL(string: "https://cdn.example.com/diagram.jpg")!)
        let manifest = RawArticleManifest(
            storyID: storyID,
            sourceURL: URL(string: "https://example.com/pipeline")!,
            fallbackTitle: "Fast Pipeline Deep Dive",
            rawHTMLFilename: ArticleArchiver.rawHTMLFilename,
            heroImageFilename: nil,
            imageFilesByCanonicalKey: [imgKey: "img_0.jpg"],
            imageBytesByFilename: ["img_0.jpg": 4_096],
            downloadedBytes: Int64(rawHTML.utf8.count) + 4_096,
            fetchedAt: .now
        )
        _ = try await fileStore.writeFile(try JSONEncoder().encode(manifest), storyID: storyID, filename: ArticleArchiver.rawManifestFilename)

        var settings = DownloadSettings()
        settings.archiveMode = .fullWebArchive
        settings.enableOnDeviceIntelligenceCleaning = false

        let result = try await archiver.processStagedArticleFastOffline(
            storyID: storyID,
            settings: settings,
            preloadedManifest: manifest,
            allowOnlineWebArchive: true,
            deferUpgrades: true
        )

        #expect(result.status == .readerCached)
        #expect(result.needsWebArchiveUpgrade)
        #expect(result.archive?.readerHTMLPath == "reader.html")
        #expect(result.archive?.webArchivePath == "web_fallback.html")
        #expect((result.archive?.byteSize ?? 0) >= 4_096 + Int64(rawHTML.utf8.count))

        let dir = try await fileStore.storyDirectory(for: storyID)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("reader.html").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("web_fallback.html").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(ArticleArchiver.rawHTMLFilename).path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(ArticleArchiver.rawManifestFilename).path))
    }

    @Test @MainActor func readabilityBridgeJSPreprocessorHandlesDistillIframesAndTableIcons() async throws {
        let html = """
        <!doctype html><html><head><title>Distill Interactive Study</title></head><body>
          <d-front-matter>{"title":"Distill Interactive Study"}</d-front-matter>
          <d-article>
            <h1>Distill Interactive Study</h1>
            <p>Running pre-Readability DOM preparation directly inside WebKit avoids a redundant SwiftSoup parse and serialization of large raw HTML pages.</p>
            <iframe src="https://www.youtube.com/embed/abc123XYZ90" title="Walkthrough Talk" width="640" height="360"></iframe>
            <iframe src="https://doubleclick.net/ad" width="300" height="250"></iframe>
            <table>
              <thead><tr><th>Capability</th><th>Included</th></tr></thead>
              <tbody><tr><td>Offline Mode</td><td><svg class="icon-check" aria-label="included"><path d="M0 0"/></svg></td></tr></tbody>
            </table>
            <p>Every interactive embed is converted into a clean offline placeholder card while advertising iframes are removed before Readability scores the DOM.</p>
          </d-article>
          <d-appendix><p>Appendix citations to strip.</p></d-appendix>
        </body></html>
        """
        let extracted = try await ReadabilityBridge.shared.extract(
            html: html,
            baseURL: URL(string: "https://distill.pub/2026/study/")!
        )
        let content = try #require(extracted?.contentHTML)

        #expect(content.contains("tb-embed-video"))
        #expect(content.contains("https://www.youtube.com/watch?v=abc123XYZ90"))
        #expect(!content.contains("doubleclick.net"))
        #expect(!content.contains("Appendix citations to strip"))
        #expect(content.contains("✓"))
    }

    @Test func processAllPendingStagedOfflineOrdersByPriorityAndBatchesSpotlightCallback() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("ThreadbareBatchStaged-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let database = try DatabaseManager(databaseURL: tempBase.appendingPathComponent("test.sqlite"))
        let fileStore = try ArchiveFileStore(baseDirectory: tempBase)
        let repo = StoryRepository(database: database)
        let (batchStream, batchContinuation) = AsyncStream<Int>.makeStream()
        let processedOrder = OSAllocatedUnfairLock<[Int]>(initialState: [])

        let coordinator = OfflineSyncCoordinator(
            firebase: FirebaseHNClient(),
            algolia: AlgoliaHNClient(),
            archiver: ArticleArchiver(fileStore: fileStore),
            repository: repo,
            fileStore: fileStore,
            database: database,
            onBatchArchived: { entries in
                batchContinuation.yield(entries.count)
                batchContinuation.finish()
            }
        )

        let stories = try await seedAndStagePriorityStories(in: repo, fileStore: fileStore)
        #expect(stories.count == 3)

        var settings = DownloadSettings()
        settings.enableOnDeviceIntelligenceCleaning = false

        let count = await coordinator.processAllPendingStagedOffline(
            settings: settings,
            allowOnlineWebArchive: false,
            enforceStorageAfter: false,
            onProgress: { progress in
                if progress.storyStage != nil, let sid = progress.storyID {
                    processedOrder.withLock { $0.append(sid) }
                }
            }
        )

        #expect(count == 3)
        #expect(await fileStore.listStagedStoryIDs().isEmpty)
        let startedOrder = processedOrder.withLock { $0 }
        #expect(startedOrder.first == 703)
        let recordedBatches = await collectBatchCounts(from: batchStream, timeoutSeconds: 15)
        #expect(recordedBatches == [3])
    }
}

@Test func intelligenceHeuristicsGateCleanHeadersAndLargeEditorialImages() throws {
    #expect(!ArticleIntelligenceCleaner.needsHeaderNormalization(
        rawTitle: "Designing Fast Offline Storage",
        existingByline: "Jane Doe",
        existingExcerpt: "A concise look at WAL SQLite and APFS rename patterns on iOS."
    ))
    #expect(ArticleIntelligenceCleaner.needsHeaderNormalization(
        rawTitle: "Designing Fast Offline Storage | TechBlog",
        existingByline: "Jane Doe",
        existingExcerpt: "A concise look at WAL SQLite."
    ))
    #expect(ArticleIntelligenceCleaner.needsHeaderNormalization(
        rawTitle: "Designing Fast Offline Storage",
        existingByline: "By Jane Doe · Dec 24, 2026",
        existingExcerpt: "A concise look at WAL SQLite."
    ))
    #expect(ArticleIntelligenceCleaner.needsHeaderNormalization(
        rawTitle: "Designing Fast Offline Storage",
        existingByline: "Jane Doe",
        existingExcerpt: "Subscribe to our weekly newsletter for updates."
    ))

    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ThreadbareImageGate-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let editorialPhotoURL = tempDir.appendingPathComponent("photo.png")
    try writeTestPNG(width: 800, height: 500, to: editorialPhotoURL)
    let smallAvatarURL = tempDir.appendingPathComponent("avatar.png")
    try writeTestPNG(width: 180, height: 180, to: smallAvatarURL)
    let thinBannerURL = tempDir.appendingPathComponent("banner.png")
    try writeTestPNG(width: 900, height: 120, to: thinBannerURL)

    #expect(!ArticleIntelligenceCleaner.shouldClassifyImageWithModel(
        at: editorialPhotoURL, existingAlt: "Architecture diagram of the offline sync pipeline", hasCaption: false
    ))
    #expect(!ArticleIntelligenceCleaner.shouldClassifyImageWithModel(
        at: editorialPhotoURL, existingAlt: nil, hasCaption: true
    ))
    #expect(ArticleIntelligenceCleaner.shouldClassifyImageWithModel(
        at: editorialPhotoURL, existingAlt: nil, hasCaption: false
    ))
    #expect(ArticleIntelligenceCleaner.shouldClassifyImageWithModel(
        at: smallAvatarURL, existingAlt: "Author portrait headshot", hasCaption: false
    ))
    #expect(ArticleIntelligenceCleaner.shouldClassifyImageWithModel(
        at: thinBannerURL, existingAlt: "Promotional banner graphic", hasCaption: true
    ))
}

private func collectBatchCounts(from stream: AsyncStream<Int>, timeoutSeconds: UInt64) async -> [Int] {
    await withTaskGroup(of: [Int]?.self) { group in
        group.addTask {
            var counts: [Int] = []
            for await count in stream { counts.append(count) }
            return counts
        }
        group.addTask {
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first ?? []
    }
}

private func seedAndStagePriorityStories(in repo: StoryRepository, fileStore: ArchiveFileStore) async throws -> [Story] {
    let firstStory = Story(id: 701, title: "Rank 0 Story", url: URL(string: "https://example.com/1"), author: "a", score: 100, commentCount: 5, createdAt: .now)
    let secondStory = Story(id: 702, title: "Rank 1 Story", url: URL(string: "https://example.com/2"), author: "b", score: 90, commentCount: 4, createdAt: .now)
    let bookmarkedStory = Story(id: 703, title: "Bookmarked Story", url: URL(string: "https://example.com/3"), author: "c", score: 80, commentCount: 3, createdAt: .now)
    let stories = [firstStory, secondStory, bookmarkedStory]
    try await repo.upsertStories(stories, for: .top)
    try await repo.updateBookmarkFlag(storyID: 703, isBookmarked: true)

    for story in stories {
        let html = "<!doctype html><html><head><title>\(story.title)</title></head><body><article><h1>\(story.title)</h1><p>Substantial article body for \(story.title) verifying pipelined offline processing and batch indexing across concurrent workers cleanly.</p><p>Second paragraph ensures Readability extraction exceeds threshold cleanly on every article.</p></article></body></html>"
        _ = try await fileStore.writeFile(Data(html.utf8), storyID: story.id, filename: ArticleArchiver.rawHTMLFilename)
        let manifest = RawArticleManifest(
            storyID: story.id, sourceURL: story.url!, fallbackTitle: story.title,
            rawHTMLFilename: ArticleArchiver.rawHTMLFilename, heroImageFilename: nil,
            imageFilesByCanonicalKey: [:], downloadedBytes: Int64(html.utf8.count), fetchedAt: .now
        )
        _ = try await fileStore.writeFile(try JSONEncoder().encode(manifest), storyID: story.id, filename: ArticleArchiver.rawManifestFilename)
    }
    return stories
}

private func writeTestPNG(width: Int, height: Int, to url: URL) throws {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    let cgImage = try #require(ctx.makeImage())
    let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(dest, cgImage, nil)
    #expect(CGImageDestinationFinalize(dest))
}
