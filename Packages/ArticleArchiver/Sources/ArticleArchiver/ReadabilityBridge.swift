import Foundation
import WebKit

public struct ReadabilityExtraction: Sendable {
    public let title: String?
    public let byline: String?
    public let excerpt: String?
    public let contentHTML: String
    public let textContent: String
}

/// Executes bundled `@mozilla/readability` (`Readability.js`) + `ReadabilityPreprocess.js` locally
/// inside a reusable offscreen `WKWebView` using WebKit's native C++ `DOMParser` on `about:blank` —
/// zero external network requests, zero redundant SwiftSoup raw-HTML parse/re-serialization, and
/// automatic idle teardown after bulk processing to reclaim WebContent memory.
@MainActor
public final class ReadabilityBridge {
    public static let shared = ReadabilityBridge()
    static let idleTeardownSeconds: UInt64 = 45

    private let readabilityJS: String?
    private let preprocessJS: String?
    private var reusableWebView: WKWebView?
    private var readyTask: Task<WKWebView, Error>?
    private var loadDelegate: BlankPageLoadDelegate?
    private var webViewGeneration = 0
    private var activeExtractions = 0
    private var idleTeardownTask: Task<Void, Never>?

    public init(bundle: Bundle? = nil) {
        let resolvedBundle = bundle ?? Bundle.module
        self.readabilityJS = Self.loadScript(named: "Readability", in: resolvedBundle)
        self.preprocessJS = Self.loadScript(named: "ReadabilityPreprocess", in: resolvedBundle)
    }

    private static func loadScript(named name: String, in bundle: Bundle) -> String? {
        let candidateURL = bundle.url(forResource: name, withExtension: "js")
            ?? Bundle.main.url(forResource: name, withExtension: "js")
        guard let url = candidateURL else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    public var isAvailable: Bool { readabilityJS != nil }

    /// Warms up the reusable offscreen `WKWebView` + injected scripts during Phase 1 so the
    /// first Phase 2 article pays zero WebContent cold-start latency.
    public func prewarm() {
        guard let readabilityJS, readyTask == nil else { return }
        cancelIdleTeardown()
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.ensureReadyWebView(with: readabilityJS)
            if self.activeExtractions == 0 {
                self.scheduleIdleTeardown()
            }
        }
    }

    public func releaseIdleWebView() {
        guard activeExtractions == 0 else { return }
        resetWebView()
    }

    private static let extractScript = """
    const parser = new DOMParser();
    const parsedDoc = parser.parseFromString(rawHTML, "text/html");
    if (baseHref) {
        const baseEl = parsedDoc.createElement("base");
        baseEl.href = baseHref;
        parsedDoc.head.prepend(baseEl);
    }
    if (runJSPreprocess && typeof __tbPreprocessForReadability === "function") {
        __tbPreprocessForReadability(parsedDoc, baseHref, preserveDirectVideos);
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
        cancelIdleTeardown()
        activeExtractions += 1
        defer {
            activeExtractions = max(0, activeExtractions - 1)
            if activeExtractions == 0 { scheduleIdleTeardown() }
        }

        let useJSPreprocess = preprocessJS != nil
        let inputHTML: String
        if useJSPreprocess {
            inputHTML = html
        } else {
            inputHTML = await Task.detached(priority: .utility) {
                ArticleHTMLPreprocessor.prepareForReadability(
                    html: html,
                    baseURL: baseURL,
                    preserveDirectVideos: preserveDirectVideos
                )
            }.value
        }

        let attemptGeneration = webViewGeneration
        do {
            return try await runReadabilityScript(
                inputHTML: inputHTML,
                baseURL: baseURL,
                preserveDirectVideos: preserveDirectVideos,
                runJSPreprocess: useJSPreprocess,
                readabilityJS: readabilityJS
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Recover cleanly if the offscreen WebContent process was silently suspended/terminated,
            // without clobbering a freshly rebuilt WebView created by a concurrent extraction.
            if webViewGeneration == attemptGeneration {
                resetWebView()
            }
            return try await runReadabilityScript(
                inputHTML: inputHTML,
                baseURL: baseURL,
                preserveDirectVideos: preserveDirectVideos,
                runJSPreprocess: useJSPreprocess,
                readabilityJS: readabilityJS
            )
        }
    }

    private func runReadabilityScript(
        inputHTML: String,
        baseURL: URL,
        preserveDirectVideos: Bool,
        runJSPreprocess: Bool,
        readabilityJS: String
    ) async throws -> ReadabilityExtraction? {
        let webView = try await ensureReadyWebView(with: readabilityJS)
        let raw = try await webView.callAsyncJavaScript(
            Self.extractScript,
            arguments: [
                "rawHTML": inputHTML,
                "baseHref": baseURL.absoluteString,
                "preserveDirectVideos": preserveDirectVideos,
                "runJSPreprocess": runJSPreprocess,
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
        let onReset: @MainActor () -> Void = { [weak self] in
            self?.resetWebView()
        }
        let preprocessSource = preprocessJS
        let task = Task<WKWebView, Error> { @MainActor in
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            if let preprocessSource {
                config.userContentController.addUserScript(WKUserScript(
                    source: preprocessSource,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true,
                    in: .defaultClient
                ))
            }
            config.userContentController.addUserScript(WKUserScript(
                source: readabilityJS,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true,
                in: .defaultClient
            ))

            let webView = WKWebView(frame: .zero, configuration: config)
            let delegate = BlankPageLoadDelegate(onProcessTerminated: onReset)
            webView.navigationDelegate = delegate
            self.reusableWebView = webView
            self.loadDelegate = delegate

            webView.loadHTMLString("<!doctype html><html><head></head><body></body></html>", baseURL: nil)
            try await delegate.waitUntilFinished(timeoutSeconds: 45)
            return webView
        }
        self.readyTask = task
        do {
            return try await task.value
        } catch {
            resetWebView()
            throw error
        }
    }

    private func cancelIdleTeardown() {
        idleTeardownTask?.cancel()
        idleTeardownTask = nil
    }

    private func scheduleIdleTeardown() {
        idleTeardownTask?.cancel()
        idleTeardownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleTeardownSeconds))
            guard !Task.isCancelled else { return }
            self?.releaseIdleWebView()
        }
    }

    private func resetWebView() {
        webViewGeneration += 1
        cancelIdleTeardown()
        readyTask?.cancel()
        readyTask = nil
        reusableWebView?.stopLoading()
        reusableWebView?.navigationDelegate = nil
        reusableWebView = nil
        loadDelegate = nil
    }
}

@MainActor
private final class BlankPageLoadDelegate: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var isFinished = false
    private var finishedError: Error?
    private let onProcessTerminated: () -> Void

    init(onProcessTerminated: @escaping () -> Void) {
        self.onProcessTerminated = onProcessTerminated
    }

    func waitUntilFinished(timeoutSeconds: UInt64) async throws {
        if isFinished {
            if let finishedError { throw finishedError }
            return
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                if isFinished {
                    if let finishedError { cont.resume(throwing: finishedError) } else { cont.resume() }
                    return
                }
                self.continuation = cont
                self.timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                    self?.finish(with: URLError(.timedOut))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(with: CancellationError())
            }
        }
    }

    private func finish(with error: Error? = nil) {
        timeoutTask?.cancel()
        timeoutTask = nil
        if !isFinished {
            isFinished = true
            finishedError = error
        }
        guard let pending = continuation else { return }
        continuation = nil
        if let error { pending.resume(throwing: error) } else { pending.resume() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(with: error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(with: error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(with: URLError(.networkConnectionLost)); onProcessTerminated() }
}
