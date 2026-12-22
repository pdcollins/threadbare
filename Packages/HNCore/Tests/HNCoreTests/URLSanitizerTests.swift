import Foundation
import Testing
@testable import HNCore

@Test func stripsTrackingParameters() {
    let raw = URL(string: "https://example.com/post?id=42&utm_source=hn&fbclid=abc123")!
    let clean = URLSanitizer.sanitize(raw)
    #expect(clean.absoluteString == "https://example.com/post?id=42")
}
