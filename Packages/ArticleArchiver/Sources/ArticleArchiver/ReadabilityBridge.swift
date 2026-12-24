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
    private var readyTask: Task<WKWebView, Error>?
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

    private static let extractScript = """
    const parser = new DOMParser();
    const parsedDoc = parser.parseFromString(rawHTML, "text/html");
    if (baseHref) {
        const baseEl = parsedDoc.createElement("base");
        baseEl.href = baseHref;
        parsedDoc.head.prepend(baseEl);
    }
    if (typeof Readability === "undefined") { return null; }
    const article = new Readability(parsedDoc, {
        charThreshold: 200,
        classesToPreserve: preservedClasses
    }).parse();
    if (!article || !article.content) { return null; }
    return {
        title: article.title || "",
        byline: article.byline || "",
        excerpt: article.excerpt || "",
        content: article.content || "",
        textContent: article.textContent || ""
    };
    """

    public func extract(
        html: String,
        baseURL: URL,
        preserveDirectVideos: Bool = false
    ) async throws -> ReadabilityExtraction? {
        guard let readabilityJS else { return nil }
        // Run heavy SwiftSoup + regex HTML preprocessing off the main thread so scrolling stays 120Hz smooth.
        let preparedHTML = await Task.detached(priority: .utility) {
            ArticleHTMLPreprocessor.prepareForReadability(
                html: html,
                baseURL: baseURL,
                preserveDirectVideos: preserveDirectVideos
            )
        }.value
        let webView = try await ensureReadyWebView(with: readabilityJS)

        let raw = try await webView.callAsyncJavaScript(
            Self.extractScript,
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
        if let existingTask = readyTask {
            return try await existingTask.value
        }
        let task = Task<WKWebView, Error> { @MainActor in
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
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
            self.loadDelegate = nil
            return webView
        }
        self.readyTask = task
        do {
            return try await task.value
        } catch {
            self.readyTask = nil
            self.reusableWebView = nil
            self.loadDelegate = nil
            throw error
        }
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

/// Reuses a single offscreen `WKWebView` + precompiled content blocker rule list for WebArchive capture
/// instead of cold-booting a new WebContent process on `@MainActor` for every article during bulk sync.
/// Captures are strictly serialized so concurrent sync/prefetch tasks can never clobber each other's load.
@MainActor
internal final class WebArchiveCaptureHost {
    static let shared = WebArchiveCaptureHost()

    private var webViewWithBlocker: WKWebView?
    private var webViewPlain: WKWebView?
    private var cachedRuleList: WKContentRuleList?
    private var hasAttemptedRuleCompile = false
    private var isCapturing = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func capture(url: URL, stripTrackers: Bool) async throws -> Data {
        await acquireSlot()
        defer { releaseSlot() }

        let webView = await ensureWebView(stripTrackers: stripTrackers)
        let delegate = NavigationCompletionDelegate()
        webView.navigationDelegate = delegate
        webView.load(URLRequest(url: url))
        defer {
            webView.stopLoading()
            webView.navigationDelegate = nil
        }
        try await delegate.waitForLoad(timeoutSeconds: 15)

        // Reject blank/failed navigations so we never persist an empty `.webarchive`.
        guard let loadedURL = webView.url, loadedURL.absoluteString != "about:blank" else {
            throw URLError(.cannotLoadFromNetwork)
        }
        let hasBody = (try? await webView.evaluateJavaScript(
            "Boolean(document.body && (document.body.innerText.trim().length > 0 || document.querySelectorAll('img,video,svg,canvas').length > 0))"
        ) as? Bool) ?? true
        guard hasBody else {
            throw URLError(.zeroByteResource)
        }

        let archiveData: Data = try await withCheckedThrowingContinuation { continuation in
            webView.createWebArchiveData { result in
                continuation.resume(with: result)
            }
        }
        guard archiveData.count >= 512 else {
            throw URLError(.zeroByteResource)
        }
        return archiveData
    }

    private func acquireSlot() async {
        guard isCapturing else {
            isCapturing = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func releaseSlot() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            isCapturing = false
        }
    }

    private func ensureWebView(stripTrackers: Bool) async -> WKWebView {
        if stripTrackers {
            if let existing = webViewWithBlocker { return existing }
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            if !hasAttemptedRuleCompile {
                hasAttemptedRuleCompile = true
                cachedRuleList = await ContentBlockerRules.compileRuleList()
            }
            if let ruleList = cachedRuleList {
                config.userContentController.add(ruleList)
            }
            let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 1200), configuration: config)
            webViewWithBlocker = webView
            return webView
        }
        if let existing = webViewPlain { return existing }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 1200), configuration: config)
        webViewPlain = webView
        return webView
    }
}

@MainActor
private final class NavigationCompletionDelegate: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var timeoutTask: Task<Void, Never>?

    func waitForLoad(timeoutSeconds: UInt64) async throws {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            self.timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                guard let self, let pending = self.continuation else { return }
                self.continuation = nil
                pending.resume(throwing: URLError(.timedOut))
            }
        }
    }

    private func finish(with error: Error? = nil) {
        timeoutTask?.cancel()
        timeoutTask = nil
        guard let pending = continuation else { return }
        continuation = nil
        if let error { pending.resume(throwing: error) } else { pending.resume() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(with: error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(with: error)
    }
}
