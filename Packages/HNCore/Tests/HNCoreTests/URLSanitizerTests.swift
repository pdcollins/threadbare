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
