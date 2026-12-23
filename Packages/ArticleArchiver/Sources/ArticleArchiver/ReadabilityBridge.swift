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
    private var webViewReady = false
    private var loadDelegate: BlankPageLoadDelegate?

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
        let preparedHTML = ArticleHTMLPreprocessor.prepareForReadability(html: html, baseURL: baseURL)
        let webView = try await ensureReadyWebView(with: readabilityJS)

        let script = """
        const parser = new DOMParser();
        const parsedDoc = parser.parseFromString(rawHTML, "text/html");
        if (baseHref) {
            const baseEl = parsedDoc.createElement("base");
            baseEl.href = baseHref;
            parsedDoc.head.prepend(baseEl);
        }
        if (typeof Readability === "undefined") {
            return null;
        }
        const article = new Readability(parsedDoc, {
            charThreshold: 200,
            classesToPreserve: preservedClasses
        }).parse();
        if (!article || !article.content) {
            return null;
        }
        return {
            title: article.title || "",
            byline: article.byline || "",
            excerpt: article.excerpt || "",
            content: article.content || "",
            textContent: article.textContent || ""
        };
        """

        let raw = try await webView.callAsyncJavaScript(
            script,
            arguments: [
                "rawHTML": preparedHTML,
                "baseHref": baseURL.absoluteString,
                "preservedClasses": ArticleHTMLPreprocessor.preservedClasses
            ],
            in: nil,
            contentWorld: .defaultClient
        )
        guard let dict = raw as? [String: String], let content = dict["content"], !content.isEmpty else {
            return nil
        }

        return ReadabilityExtraction(
            title: dict["title"]?.isEmpty == true ? nil : dict["title"],
            byline: dict["byline"]?.isEmpty == true ? nil : dict["byline"],
            excerpt: dict["excerpt"]?.isEmpty == true ? nil : dict["excerpt"],
            contentHTML: content,
            textContent: dict["textContent"] ?? ""
        )
    }

    private func ensureReadyWebView(with readabilityJS: String) async throws -> WKWebView {
        if let existing = reusableWebView, webViewReady {
            return existing
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        // Inject into `.defaultClient` so `callAsyncJavaScript(..., contentWorld: .defaultClient)` sees `Readability`.
        let userScript = WKUserScript(
            source: readabilityJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .defaultClient
        )
        config.userContentController.addUserScript(userScript)

        let webView = WKWebView(frame: .zero, configuration: config)
        let delegate = BlankPageLoadDelegate()
        webView.navigationDelegate = delegate
        self.reusableWebView = webView
        self.loadDelegate = delegate

        webView.loadHTMLString("<!doctype html><html><head></head><body></body></html>", baseURL: nil)
        try await delegate.waitUntilFinished()
        self.webViewReady = true
        self.loadDelegate = nil
        return webView
    }
}

@MainActor
private final class BlankPageLoadDelegate: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?

    func waitUntilFinished() async throws {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        continuation?.resume()
        continuation = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        continuation?.resume(throwing: error)
        continuation = nil
    }
}
