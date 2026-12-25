@testable import ArticleArchiver
import Foundation
import OfflineStorage
import SwiftSoup
import Testing

/// Serializes all WebKit-dependent tests (`ReadabilityBridge` / `WKContentRuleList`) onto a single
/// warm offscreen `WKWebView` so slow CI simulators never suffer parallel WebContent boot storms.
@Suite(.serialized)
struct WebKitArchiverTests {
    @Test @MainActor func readabilityJSExtractsCleanArticleAndStripsNavigation() async throws {
        let bridge = ReadabilityBridge.shared
        #expect(bridge.isAvailable)

        let sampleHTML = """
        <!doctype html>
        <html>
          <head><title>Frontier AI in Science</title></head>
          <body>
            <header><nav><a href="/">Home</a><button>Share this post</button></nav></header>
            <main>
              <article>
                <h1>Frontier AI in Science</h1>
                <p class="byline">By Jane Researcher</p>
                <p>Scientific discovery is entering a new chapter as researchers combine domain simulations with open-weight models across physics, chemistry, and molecular biology.</p>
                <p>By working closely with public laboratories and publishing reproducible benchmarks, independent teams can verify every experimental claim end to end.</p>
                <p>This collaboration brings transparent tooling directly into university workflows while keeping datasets open and verifiable for future generations of scientists.</p>
              </article>
            </main>
            <footer><p>Copyright 2026 Example Corp</p></footer>
          </body>
        </html>
        """
        let extracted = try await bridge.extract(html: sampleHTML, baseURL: URL(string: "https://example.com/ai")!)
        #expect(extracted != nil)
        #expect(extracted?.title?.contains("Frontier AI in Science") == true)
        #expect(extracted?.textContent.contains("Scientific discovery is entering a new chapter") == true)
        #expect(extracted?.contentHTML.contains("Share this post") == false)
    }

    @Test @MainActor func contentBlockerRulesCompileInWebKitWithoutDisjunctionErrors() async throws {
        let data = Data(ContentBlockerRules.rulesJSON.utf8)
        let json = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        #expect(json != nil)
        #expect((json?.count ?? 0) >= 10)
        #expect(!ContentBlockerRules.rulesJSON.contains("|"))

        let compiled = await ContentBlockerRules.compileRuleList()
        #expect(compiled != nil)
    }

    @Test func processesStagedRawArticleCompletelyOfflineAndCleansUpTempFiles() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("ThreadbareTwoPhaseTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let fileStore = try ArchiveFileStore(baseDirectory: tempBase)
        let archiver = ArticleArchiver(fileStore: fileStore)
        let storyID = 987_654
        try await stageSampleOfflineArticle(in: fileStore, storyID: storyID)

        #expect(await fileStore.listStagedStoryIDs() == [storyID])
        #expect(archiver.hasStagedRawPayload(storyID: storyID))

        var settings = DownloadSettings()
        settings.enableOnDeviceIntelligenceCleaning = false
        let (archive, status) = try await archiver.processStagedArticleOffline(
            storyID: storyID,
            settings: settings,
            allowOnlineWebArchive: false
        )

        #expect(status == .readerCached)
        #expect(archive?.extractedTitle == "Orbital Flight Report")
        #expect(archive?.readerHTMLPath == "reader.html")

        let dir = try await fileStore.storyDirectory(for: storyID)
        let readerHTML = try String(contentsOf: dir.appendingPathComponent("reader.html"), encoding: .utf8)
        #expect(readerHTML.contains("img_0.jpg"))
        #expect(!readerHTML.contains("Subscribe"))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(ArticleArchiver.rawHTMLFilename).path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(ArticleArchiver.rawManifestFilename).path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("unused_sidebar.jpg").path))
        #expect(await fileStore.listStagedStoryIDs().isEmpty)
    }

    @Test func unprocessableReaderPagePreservesOfflineWebFallbackInsteadOfFailing() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("ThreadbareWebFallbackTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let fileStore = try ArchiveFileStore(baseDirectory: tempBase)
        let archiver = ArticleArchiver(fileStore: fileStore)
        let storyID = 987_655

        // Minimal JS-rendered app shell with no extractable Reader body text
        let spaHTML = """
        <!doctype html><html><head><title>Interactive App</title></head>
        <body><div id="root"></div><script>window.__APP__ = { state: "hydrated-client-side" };</script></body></html>
        """
        _ = try await fileStore.writeFile(Data(spaHTML.utf8), storyID: storyID, filename: ArticleArchiver.rawHTMLFilename)
        let manifest = RawArticleManifest(
            storyID: storyID,
            sourceURL: URL(string: "https://example.com/spa")!,
            fallbackTitle: "Interactive App",
            rawHTMLFilename: ArticleArchiver.rawHTMLFilename,
            heroImageFilename: nil,
            imageFilesByCanonicalKey: [:],
            downloadedBytes: Int64(spaHTML.utf8.count),
            fetchedAt: .now
        )
        _ = try await fileStore.writeFile(try JSONEncoder().encode(manifest), storyID: storyID, filename: ArticleArchiver.rawManifestFilename)

        var settings = DownloadSettings()
        settings.archiveMode = .readerWithImages
        settings.enableOnDeviceIntelligenceCleaning = false
        let (archive, status) = try await archiver.processStagedArticleOffline(
            storyID: storyID,
            settings: settings,
            allowOnlineWebArchive: false
        )

        #expect(status == .webArchiveOnly)
        #expect(archive?.readerHTMLPath == nil)
        #expect(archive?.webArchivePath == "web_fallback.html")
        #expect((archive?.byteSize ?? 0) >= Int64(spaHTML.utf8.count))
        let dir = try await fileStore.storyDirectory(for: storyID)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("web_fallback.html").path))
    }
}

@Test func sanitizerStripsButtonsSVGsInlineStylesAndDuplicateTitles() throws {
    let messyHTML = """
    <div>
      <h1>Introducing Verified ZDR</h1>
      <button class="toc-toggle"><svg width="24" height="24"><path d="M0 0"/></svg> Why we are doing this</button>
      <div class="table-of-contents"><a href="#s1">Who qualifies</a></div>
      <p style="position: absolute; top: 0; color: red;" class="overlap">Real article paragraph one.</p>
      <p>Real article paragraph two with <a href="https://example.com" onclick="track()">clean link</a>.</p>
    </div>
    """
    let doc = try SwiftSoup.parse(messyHTML)
    try ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: "OpenRouter Introduces \"Verified ZDR\"")
    let cleaned = try doc.body()?.html() ?? ""

    #expect(!cleaned.contains("<button"))
    #expect(!cleaned.contains("<svg"))
    #expect(!cleaned.contains("position: absolute"))
    #expect(!cleaned.contains("onclick"))
    #expect(!cleaned.contains("Who qualifies"))
    #expect(cleaned.contains("Real article paragraph one."))
    #expect(cleaned.contains("href=\"https://example.com\""))
}

@Test func detectsCloudflareAndAntiBotChallenges() {
    let challenge = "<html><head><title>Just a moment...</title></head><body>cf-browser-verification</body></html>"
    #expect(ArticleArchiver.looksLikeAntiBotChallenge(challenge))

    let normalArticle = "<html><body><article><h1>Hello World</h1><p>Real blog content.</p></article></body></html>"
    #expect(!ArticleArchiver.looksLikeAntiBotChallenge(normalArticle))
}

@Test func infersImageExtensionsFromMimeAndURL() {
    let url = URL(string: "https://example.com/diagram.webp")!
    #expect(ArticleArchiver.imageFileExtension(mimeType: "image/png", url: url) == "png")
    #expect(ArticleArchiver.imageFileExtension(mimeType: "image/svg+xml", url: url) == "svg")
    #expect(ArticleArchiver.imageFileExtension(mimeType: nil, url: url) == "webp")
    #expect(ArticleArchiver.imageFileExtension(mimeType: nil, url: URL(string: "https://example.com/image")!) == "jpg")
}

@Test func extractsHeroImageFromOpenGraphMeta() {
    let html = """
    <html><head>
      <meta property="og:image" content="/images/hero.png" />
    </head><body><p>Article</p></body></html>
    """
    let hero = ArticleArchiver.extractHeroImageURL(from: html, baseURL: URL(string: "https://example.com/post")!)
    #expect(hero?.absoluteString == "https://example.com/images/hero.png")
}

@Test func resolvesHighestResolutionImageCandidatesFromPictureSrcsetAndAnchor() throws {
    let html = """
    <a href="https://example.com/full-diagram.png">
      <picture>
        <source srcset="https://example.com/small.jpg 400w, https://example.com/ultra.jpg 2400w" />
        <img src="https://example.com/thumb.jpg" data-orig-file="https://example.com/master.png" srcset="https://example.com/med.jpg 800w, https://example.com/large.jpg 1600w" />
      </picture>
    </a>
    """
    let doc = try SwiftSoup.parse(html, "https://example.com/post")
    let img = try #require(try doc.select("img").first())
    let candidates = ArticleArchiver.resolveFullResImageCandidates(
        for: img,
        baseURL: URL(string: "https://example.com/post")!
    )
    #expect(candidates.first?.absoluteString == "https://example.com/master.png")
    #expect(candidates.contains { $0.absoluteString == "https://example.com/ultra.jpg" })
    #expect(candidates.contains { $0.absoluteString == "https://example.com/large.jpg" })
    let ultraIndex = try #require(candidates.firstIndex { $0.absoluteString == "https://example.com/ultra.jpg" })
    let smallIndex = try #require(candidates.firstIndex { $0.absoluteString == "https://example.com/small.jpg" })
    #expect(ultraIndex < smallIndex)
}

@Test func intelligenceCleanerSelectsBorderlinePromoBlocksNotLongProse() throws {
    let html = """
    <body>
      <p>Subscribe to our weekly newsletter for more AI updates!</p>
      <p>This is a substantial body paragraph of real journalism explaining the engineering tradeoffs behind reusable orbital launch vehicles and propellant management during re-entry, exceeding three hundred and fifty characters of authentic prose so the candidate selector must never consider pruning it from the article under any circumstances.</p>
      <figure><img src="img_0.jpg" /></figure>
      <p>Related Posts: Check out our top 10 links</p>
    </body>
    """
    let doc = try SwiftSoup.parse(html)
    let children = doc.body()?.children().array() ?? []
    let candidates = ArticleIntelligenceCleaner.selectCandidateBlocks(from: children)
    let indices = Set(candidates.map(\.index))
    #expect(indices.contains(0))
    #expect(indices.contains(3))
    #expect(!indices.contains(1))
    #expect(!indices.contains(2))
}

@Test func parsesCommaBearingFutureCDNSrcsetURLsWithoutSplittingCommas() throws {
    let srcset = """
    https://cdn.mos.cms.futurecdn.net/v2/t:0,l:0,cw:1920,ch:1080,q:80,w:420/PJHM7BPs.png.webp 420w, \
    https://cdn.mos.cms.futurecdn.net/v2/t:0,l:0,cw:1920,ch:1080,q:80,w:1920/PJHM7BPs.png.webp 1920w, \
    https://cdn.mos.cms.futurecdn.net/v2/t:0,l:0,cw:1920,ch:1080,q:80,w:1200/PJHM7BPs.png.webp 1200w
    """
    let urls = ArticleArchiver.highestResolutionSrcsetURLs(
        from: [srcset],
        baseURL: URL(string: "https://www.space.com/news/live/starship")!
    )
    #expect(urls.count == 3)
    #expect(
        urls.first?.absoluteString
            == "https://cdn.mos.cms.futurecdn.net/v2/t:0,l:0,cw:1920,ch:1080,q:80,w:1920/PJHM7BPs.png.webp"
    )
    #expect(urls.allSatisfy { $0.absoluteString.hasPrefix("https://cdn.mos.cms.futurecdn.net/v2/t:0,") })
}

@Test func canonicalImageKeyDeduplicatesCDNFormatAndResizeVariants() throws {
    let webp = URL(string: "https://cdn.mos.cms.futurecdn.net/v2/t:0,w:1200/PJHM7BPs.png.webp")!
    let png = URL(string: "https://cdn.mos.cms.futurecdn.net/PJHM7BPs.png")!
    #expect(ArticleArchiver.canonicalImageKey(for: webp) == ArticleArchiver.canonicalImageKey(for: png))
}

@Test func sanitizerFormatsRawISOTimestampsAndStripsAuthorAvatars() throws {
    let liveBlogHTML = """
    <div>
      <div class="author-avatar"><img src="https://cdn.example.com/tariq-headshot.jpg" alt="Tariq" /></div>
      <p>2026-12-22T19:40:09.193Z</p>
      <h2>Starship nears landing catch attempt</h2>
      <p>The spacecraft descended cleanly toward the tower arms.</p>
    </div>
    """
    let doc = try SwiftSoup.parse(liveBlogHTML)
    try ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: "Starship Flight 16")
    let cleaned = try doc.body()?.html() ?? ""

    #expect(!cleaned.contains("tariq-headshot.jpg"))
    #expect(!cleaned.contains("2026-12-22T19:40:09.193Z"))
    #expect(cleaned.contains("Dec 22, 2026"))
    #expect(cleaned.contains("Starship nears landing catch attempt"))
}

private func stageSampleOfflineArticle(in fileStore: ArchiveFileStore, storyID: Int) async throws {
    let rawHTML = """
    <!doctype html><html><head><title>Orbital Flight Report</title></head><body>
    <header><nav><button>Subscribe</button></nav></header>
    <article><h1>Orbital Flight Report</h1>
    <p>The spacecraft completed its orbital insertion burn and telemetry remained nominal across every stage of the flight test.</p>
    <figure><img src="https://cdn.example.com/rocket.jpg" alt="Rocket launch" /></figure>
    <p>Engineering teams confirmed all thermal protection tiles performed within design margins during atmospheric re-entry and recovery.</p>
    </article></body></html>
    """
    _ = try await fileStore.writeFile(Data(rawHTML.utf8), storyID: storyID, filename: ArticleArchiver.rawHTMLFilename)
    _ = try await fileStore.writeFile(Data([0xFF, 0xD8, 0xFF, 0xD9]), storyID: storyID, filename: "img_0.jpg")
    _ = try await fileStore.writeFile(Data([0xFF, 0xD8, 0xFF, 0xD9]), storyID: storyID, filename: "unused_sidebar.jpg")
    let keptKey = ArticleArchiver.canonicalImageKey(for: URL(string: "https://cdn.example.com/rocket.jpg")!)
    let unusedKey = ArticleArchiver.canonicalImageKey(for: URL(string: "https://cdn.example.com/sidebar.jpg")!)
    let manifest = RawArticleManifest(
        storyID: storyID,
        sourceURL: URL(string: "https://example.com/flight-report")!,
        fallbackTitle: "Orbital Flight Report",
        rawHTMLFilename: ArticleArchiver.rawHTMLFilename,
        heroImageFilename: nil,
        imageFilesByCanonicalKey: [keptKey: "img_0.jpg", unusedKey: "unused_sidebar.jpg"],
        downloadedBytes: 512,
        fetchedAt: .now
    )
    let manifestData = try JSONEncoder().encode(manifest)
    _ = try await fileStore.writeFile(manifestData, storyID: storyID, filename: ArticleArchiver.rawManifestFilename)
}

@Test func downloadSettingsDefaultsAndByteCalculations() throws {
    let settings = DownloadSettings()
    #expect(settings.maxPDFBytes == 35 * 1_024 * 1_024)
    #expect(settings.maxVideoBytes == 25 * 1_024 * 1_024)
    #expect(!settings.enableOfflineVideoDownloads)
    #expect(settings.maxStorageBytes == 500 * 1_024 * 1_024)
    #expect(settings.respectLowDataMode)
    #expect(settings.respectLowPowerMode)
    #expect(settings.wifiOnly)

    let encoded = try JSONEncoder().encode(settings)
    let decoded = try JSONDecoder().decode(DownloadSettings.self, from: encoded)
    #expect(decoded == settings)
}

private final class MockChunkedURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var responseData = Data()
    nonisolated(unsafe) static var contentType = "text/html; charset=utf-8"

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url ?? URL(string: "https://example.test/")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": Self.contentType]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let payload = Self.responseData
        let chunkSize = 4_096
        var offset = 0
        while offset < payload.count {
            let end = min(offset + chunkSize, payload.count)
            client?.urlProtocol(self, didLoad: payload.subdata(in: offset..<end))
            offset = end
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Test func boundedHTTPDownloaderStreamsChunksAndEnforcesByteCap() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockChunkedURLProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }

    let sampleHTML = Data(String(repeating: "<p>Offline reader payload chunk.</p>", count: 400).utf8)
    MockChunkedURLProtocol.responseData = sampleHTML
    MockChunkedURLProtocol.contentType = "text/html; charset=utf-8"

    let req = URLRequest(url: URL(string: "https://example.test/post")!)
    let (fetched, response) = try await BoundedHTTPDownloader.fetch(using: session, request: req, maxBytes: Int64(sampleHTML.count + 1_024))
    #expect(fetched == sampleHTML)
    #expect((response as? HTTPURLResponse)?.statusCode == 200)

    var threwOverflow = false
    do {
        _ = try await BoundedHTTPDownloader.fetch(using: session, request: req, maxBytes: 1_024)
    } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
        threwOverflow = true
    }
    #expect(threwOverflow)
}
