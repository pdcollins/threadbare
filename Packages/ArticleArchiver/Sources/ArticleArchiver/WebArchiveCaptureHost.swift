import Foundation
import WebKit

/// Reuses a bounded pool of offscreen `WKWebView` instances + precompiled content blocker rule list
/// for WebArchive capture instead of cold-booting a WebContent process per article or strictly
/// serializing every slow page load behind a single view. Automatically tears down idle views
/// after bulk capture finishes to reclaim Jetsam-counted WebContent memory.
@MainActor
internal final class WebArchiveCaptureHost {
    static let shared = WebArchiveCaptureHost()
    nonisolated static let maxConcurrentCaptures = 2
    nonisolated static let idleTeardownSeconds: UInt64 = 45

    private var idleBlockerViews: [WKWebView] = []
    private var idlePlainViews: [WKWebView] = []
    private var cachedRuleList: WKContentRuleList?
    private var hasAttemptedRuleCompile = false
    private var activeCaptures = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var idleTeardownTask: Task<Void, Never>?

    func capture(
        url: URL,
        stripTrackers: Bool,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsConstrainedNetworkAccess: Bool = true
    ) async throws -> Data {
        try Task.checkCancellation()
        cancelIdleTeardown()
        try await acquireSlot()
        defer { releaseSlot() }
        try Task.checkCancellation()

        let webView = await checkoutWebView(stripTrackers: stripTrackers)
        var shouldRecycle = true
        let delegate = WebArchiveNavigationDelegate {
            shouldRecycle = false
        }
        webView.navigationDelegate = delegate
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        request.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
        webView.load(request)
        defer {
            webView.stopLoading()
            webView.navigationDelegate = nil
            if shouldRecycle {
                webView.loadHTMLString("", baseURL: nil)
                checkinWebView(webView, stripTrackers: stripTrackers)
            }
        }
        do {
            try await delegate.waitForLoad(timeoutSeconds: 15)
            try Task.checkCancellation()
            return try await extractValidatedWebArchive(from: webView)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if (error as NSError).domain == WKErrorDomain { shouldRecycle = false }
            throw error
        }
    }

    func releaseIdleWebViews() {
        guard activeCaptures == 0 else { return }
        for view in idleBlockerViews + idlePlainViews {
            view.stopLoading()
            view.navigationDelegate = nil
        }
        idleBlockerViews.removeAll()
        idlePlainViews.removeAll()
    }

    private func extractValidatedWebArchive(from webView: WKWebView) async throws -> Data {
        guard let loadedURL = webView.url, loadedURL.absoluteString != "about:blank" else {
            throw URLError(.cannotLoadFromNetwork)
        }
        let hasBody = (try? await webView.evaluateJavaScript(
            "Boolean(document.body && (document.body.innerText.trim().length > 0 || document.querySelectorAll('img,video,svg,canvas').length > 0))"
        ) as? Bool) ?? true
        guard hasBody else { throw URLError(.zeroByteResource) }
        let archiveData: Data = try await withCheckedThrowingContinuation { continuation in
            webView.createWebArchiveData { continuation.resume(with: $0) }
        }
        guard archiveData.count >= 512 else { throw URLError(.zeroByteResource) }
        return archiveData
    }

    private func acquireSlot() async throws {
        if activeCaptures < Self.maxConcurrentCaptures {
            activeCaptures += 1
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.waiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(id: waiterID)
            }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func releaseSlot() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
        } else {
            activeCaptures = max(0, activeCaptures - 1)
            if activeCaptures == 0 {
                scheduleIdleTeardown()
            }
        }
    }

    private func checkoutWebView(stripTrackers: Bool) async -> WKWebView {
        if stripTrackers {
            if let existing = idleBlockerViews.popLast() { return existing }
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            if !hasAttemptedRuleCompile {
                hasAttemptedRuleCompile = true
                cachedRuleList = await ContentBlockerRules.compileRuleList()
            }
            if let ruleList = cachedRuleList {
                config.userContentController.add(ruleList)
            }
            return WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 1200), configuration: config)
        }
        if let existing = idlePlainViews.popLast() { return existing }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 1200), configuration: config)
    }

    private func checkinWebView(_ webView: WKWebView, stripTrackers: Bool) {
        if stripTrackers {
            if idleBlockerViews.count < Self.maxConcurrentCaptures {
                idleBlockerViews.append(webView)
            }
        } else {
            if idlePlainViews.count < Self.maxConcurrentCaptures {
                idlePlainViews.append(webView)
            }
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
            self?.releaseIdleWebViews()
        }
    }
}

@MainActor
private final class WebArchiveNavigationDelegate: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var timeoutTask: Task<Void, Never>?
    private let onProcessTerminated: () -> Void

    init(onProcessTerminated: @escaping () -> Void) {
        self.onProcessTerminated = onProcessTerminated
    }

    func waitForLoad(timeoutSeconds: UInt64) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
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
        guard let pending = continuation else { return }
        continuation = nil
        if let error { pending.resume(throwing: error) } else { pending.resume() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(with: error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(with: error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(with: URLError(.networkConnectionLost)); onProcessTerminated() }
}
