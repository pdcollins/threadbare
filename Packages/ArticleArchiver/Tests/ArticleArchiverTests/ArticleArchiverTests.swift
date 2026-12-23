@testable import ArticleArchiver
import Foundation
import SwiftSoup
import Testing

@Test @MainActor func readabilityJSExtractsCleanArticleAndStripsNavigation() async throws {
    let bridge = ReadabilityBridge()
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

@Test func downloadSettingsDefaultsAndByteCalculations() throws {
    let settings = DownloadSettings()
    #expect(settings.maxPDFBytes == 15 * 1_024 * 1_024)
    #expect(settings.maxStorageBytes == 500 * 1_024 * 1_024)
    #expect(settings.respectLowDataMode)
    #expect(settings.respectLowPowerMode)
    #expect(settings.wifiOnly)

    let encoded = try JSONEncoder().encode(settings)
    let decoded = try JSONDecoder().decode(DownloadSettings.self, from: encoded)
    #expect(decoded == settings)
}
