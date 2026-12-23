import Foundation
@testable import HNCore
import Testing

@Test func stripsTrackingParameters() {
    let raw = URL(string: "https://example.com/post?id=42&utm_source=hn&fbclid=abc123&gclid=xyz&ref=homepage")!
    let clean = URLSanitizer.sanitize(raw)
    #expect(clean.absoluteString == "https://example.com/post?id=42")
}

@Test func preservesCleanURLsAndStripsWwwDomain() {
    let raw = URL(string: "https://www.example.com/article?utm_medium=social")!
    let clean = URLSanitizer.sanitize(raw)
    #expect(clean.absoluteString == "https://www.example.com/article")

    let story = Story(
        id: 7,
        title: "Test Story",
        url: clean,
        author: "pg",
        score: 100,
        commentCount: 25,
        createdAt: .now
    )
    #expect(story.domain == "example.com")
}

@Test func generatesDeterministicSyntheticIDsAndExtractsEmbeddedLinks() {
    let bbc = URL(string: "https://www.bbc.com/news/live/c6y9948vyq7xt?utm_source=hn")!
    let firstID = URLSanitizer.stableSyntheticID(for: bbc)
    let secondID = URLSanitizer.stableSyntheticID(for: URL(string: "https://www.bbc.com/news/live/c6y9948vyq7xt")!)
    #expect(firstID == secondID)
    #expect(firstID >= 100_000_000)

    let hnPostHTML = """
    <a href="https://www.bbc.com/news/live/c6y9948vyq7xt">https://www.bbc.com/news/live/c6y9948vyq7xt</a>
    <p><a href="https://www.cnn.com/2026/12/21/science/live-news/spacex-starship-catch">https://www.cnn.com/2026/12/21/science/live-news/spacex-star...</a>
    <p>Previous thread: https://news.ycombinator.com/item?id=50997451
    """
    let links = EmbeddedLinkExtractor.extractArticleLinks(from: hnPostHTML)
    #expect(links.count == 2)
    #expect(links[0].host == "www.bbc.com")
    #expect(links[1].absoluteString == "https://www.cnn.com/2026/12/21/science/live-news/spacex-starship-catch")
}

@Test func extractsHackerNewsItemIDsAndPDFPageFragments() {
    #expect(URLSanitizer.extractHackerNewsItemID(from: URL(string: "https://news.ycombinator.com/item?id=51008021")!) == 51008021)
    #expect(URLSanitizer.extractHackerNewsItemID(from: URL(string: "threadbare://story/51008021")!) == 51008021)
    #expect(URLSanitizer.extractHackerNewsItemID(from: URL(string: "https://example.com/item?id=99")!) == nil)

    #expect(URLSanitizer.extractPDFPageNumber(from: URL(string: "https://assets.claude.com/report.pdf#page=149")!) == 149)
    #expect(URLSanitizer.extractPDFPageNumber(from: URL(string: "https://assets.claude.com/report.pdf#page=12&zoom=auto")!) == 12)
    #expect(URLSanitizer.extractPDFPageNumber(from: URL(string: "https://assets.claude.com/report.pdf")!) == nil)
}
