import Foundation
import WebKit

public struct ReadabilityExtraction: Sendable {
    public let title: String?
    public let byline: String?
    public let excerpt: String?
    public let contentHTML: String
    public let textContent: String
}

/// Executes bundled `@mozilla/readability` (`Readability.js`) locally inside a single
/// reusable offscreen WKWebView using `DOMParser` on `about:blank` — zero external network
/// requests and no per-article WebContent XPC process churn.
@MainActor
public final class ReadabilityBridge {
    public static let shared = ReadabilityBridge()

    private let readabilityJS: String?
    private var reusableWebView: WKWebView?

    public init(bundle: Bundle? = nil) {
        let resolvedBundle = bundle ?? Bundle.module
        let candidateURL = resolvedBundle.url(forResource: "Readability", withExtension: "js")
            ?? Bundle.main.url(forResource: "Readability", withExtension: "js")
        if let url = candidateURL,
           let source = try? String(contentsOf: url, encoding: .utf8) {
            self.readabilityJS = source
        } else {
            self.readabilityJS = nil
        }
    }

    public var isAvailable: Bool { readabilityJS != nil }

    public func extract(html: String, baseURL: URL) async throws -> ReadabilityExtraction? {
        guard let readabilityJS else { return nil }
        let webView = ensureWebView(with: readabilityJS)

        let script = """
        const parser = new DOMParser();
        const parsedDoc = parser.parseFromString(rawHTML, "text/html");
        if (baseHref) {
            const baseEl = parsedDoc.createElement("base");
            baseEl.href = baseHref;
            parsedDoc.head.prepend(baseEl);
        }
        const article = new Readability(parsedDoc).parse();
        return article ? {
            title: article.title || "",
            byline: article.byline || "",
            excerpt: article.excerpt || "",
            content: article.content || "",
            textContent: article.textContent || ""
        } : null;
        """

        let raw = try await webView.callAsyncJavaScript(
            script,
            arguments: ["rawHTML": html, "baseHref": baseURL.absoluteString],
            in: nil,
            contentWorld: .defaultClient
        )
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

    private func ensureWebView(with readabilityJS: String) -> WKWebView {
        if let existing = reusableWebView {
            return existing
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let script = WKUserScript(
            source: readabilityJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(script)
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: nil)
        reusableWebView = webView
        return webView
    }
}
