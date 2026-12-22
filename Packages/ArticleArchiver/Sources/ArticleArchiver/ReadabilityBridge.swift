import Foundation
import WebKit

public struct ReadabilityExtraction: Sendable {
    public let title: String?
    public let byline: String?
    public let excerpt: String?
    public let contentHTML: String
    public let textContent: String
}

/// Executes bundled `@mozilla/readability` (`Readability.js`) locally inside an isolated
/// offscreen WKWebView with zero external network calls.
@MainActor
public final class ReadabilityBridge {
    private let readabilityJS: String?

    public init(bundle: Bundle = .main) {
        if let url = bundle.url(forResource: "Readability", withExtension: "js"),
           let source = try? String(contentsOf: url, encoding: .utf8) {
            self.readabilityJS = source
        } else {
            self.readabilityJS = nil
        }
    }

    public var isAvailable: Bool { readabilityJS != nil }

    public func extract(html: String, baseURL: URL) async throws -> ReadabilityExtraction? {
        guard let readabilityJS else { return nil }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.loadHTMLString(html, baseURL: baseURL)

        // Allow DOM parse tick
        try await Task.sleep(nanoseconds: 150_000_000)

        let script = """
        \(readabilityJS)
        const docClone = document.cloneNode(true);
        const article = new Readability(docClone).parse();
        return article ? {
            title: article.title || "",
            byline: article.byline || "",
            excerpt: article.excerpt || "",
            content: article.content || "",
            textContent: article.textContent || ""
        } : null;
        """

        let raw = try await webView.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .defaultClient)
        guard let dict = raw as? [String: String], let content = dict["content"], !content.isEmpty else {
            return nil
        }

        return ReadabilityExtraction(
            title: dict["title"],
            byline: dict["byline"]?.isEmpty == true ? nil : dict["byline"],
            excerpt: dict["excerpt"]?.isEmpty == true ? nil : dict["excerpt"],
            contentHTML: content,
            textContent: dict["textContent"] ?? ""
        )
    }
}
