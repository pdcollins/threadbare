@testable import ArticleArchiver
import Foundation
import Testing

@Test @MainActor func readabilityJSResourceIsBundledAndAvailable() {
    let bridge = ReadabilityBridge()
    #expect(bridge.isAvailable)
}

@Test func contentBlockerRulesParseAsValidJSONArray() throws {
    let data = Data(ContentBlockerRules.rulesJSON.utf8)
    let json = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    #expect(json != nil)
    #expect((json?.count ?? 0) >= 4)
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
