import SwiftUI
import UIKit
import WebKit

/// Renders offline `.webarchive` files, live web previews, or local Reader Mode HTML via `loadFileURL`
/// with warm `WKWebView` pooling, live CSS typography updates (preserving scroll), scroll persistence,
/// inline highlight rendering, text-selection "Highlight", and Find-in-Page support.
struct OfflineHTMLWebView: UIViewRepresentable {
    enum Content: Equatable {
        case readerHTML(html: String, baseDirectory: URL, bodyKey: String = "")
        case webArchive(fileURL: URL, originalURL: URL, revision: TimeInterval = 0)
        case stagedRawHTML(fileURL: URL, originalURL: URL)
        case liveURL(url: URL)
    }

    let content: Content
    var poolKey: ReaderWebViewPoolKey?
    var backgroundColor: UIColor = .systemBackground
    var themeCSS: String?
    var savedHighlightQuotes: [String] = []
    var targetHighlightQuote: String?
    var initialScrollProgress: Double = 0
    var extraBottomInset: CGFloat = 0
    var findController: ReaderFindController?
    var onLinkTapped: ((URL) -> Void)?
    var onImageTapped: ((ExpandedImageItem) -> Void)?
    var onHighlightSelection: ((String) -> Void)?
    var onScrollProgressChanged: ((Double) -> Void)?
    var onDidScrollToHighlight: (() -> Void)?
    var onFirstPaint: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(onLinkTapped: onLinkTapped, onImageTapped: onImageTapped)
    }

    func makeUIView(context: Context) -> WebViewHostContainerView {
        let host = WebViewHostContainerView()
        host.backgroundColor = backgroundColor
        let entry = resolveEntry(fallbackCoordinator: context.coordinator)
        applyVisualState(to: entry.webView)
        host.attach(entry.webView)
        return host
    }

    func updateUIView(_ host: WebViewHostContainerView, context: Context) {
        host.backgroundColor = backgroundColor
        let entry = resolveEntry(fallbackCoordinator: context.coordinator)
        applyVisualState(to: entry.webView)
        host.attach(entry.webView)

        let coordinator = entry.coordinator
        coordinator.onLinkTapped = onLinkTapped
        coordinator.onImageTapped = onImageTapped
        coordinator.onScrollProgressChanged = onScrollProgressChanged
        coordinator.onDidScrollToHighlight = onDidScrollToHighlight
        coordinator.onFirstPaint = onFirstPaint
        coordinator.initialScrollProgress = initialScrollProgress
        coordinator.pendingHighlightQuotes = savedHighlightQuotes
        if let targetHighlightQuote, !targetHighlightQuote.isEmpty {
            coordinator.pendingHighlightScrollQuote = targetHighlightQuote
        }
        if let readerWebView = entry.webView as? ReaderWKWebView {
            readerWebView.onHighlightSelection = onHighlightSelection
            coordinator.readerWebView = readerWebView
        }
        findController?.bind(to: entry.webView)

        if coordinator.handleLiveCSSUpdateIfPossible(content: content, themeCSS: themeCSS, webView: entry.webView) {
            if coordinator.pendingHighlightScrollQuote != nil {
                coordinator.scrollToPendingHighlightIfReady(in: entry.webView, isFreshLoad: false, fallbackRestoreScroll: false)
            } else {
                coordinator.syncHighlightsIfNeeded(savedHighlightQuotes, in: entry.webView)
            }
            return
        }

        let performLoadIfNeeded: () -> Void = { [weak webView = entry.webView] in
            guard let webView else { return }
            Self.loadContentIfNeeded(content, into: webView, coordinator: coordinator)
            if coordinator.hasCompletedInitialPaint {
                if coordinator.pendingHighlightScrollQuote != nil {
                    coordinator.scrollToPendingHighlightIfReady(in: webView, isFreshLoad: false, fallbackRestoreScroll: false)
                } else {
                    coordinator.syncHighlightsIfNeeded(savedHighlightQuotes, in: webView)
                }
            }
        }
        host.onReadyInWindow = { [weak webView = entry.webView] in
            guard let webView else { return }
            if coordinator.needsReloadOnAttach || coordinator.lastContent != content {
                Self.loadContentIfNeeded(content, into: webView, coordinator: coordinator)
            } else if coordinator.hasCompletedInitialPaint {
                Self.verifyLiveDOMOrReload(content, in: webView, coordinator: coordinator)
                if coordinator.pendingHighlightScrollQuote != nil {
                    coordinator.scrollToPendingHighlightIfReady(in: webView, isFreshLoad: false, fallbackRestoreScroll: false)
                } else {
                    coordinator.syncHighlightsIfNeeded(savedHighlightQuotes, in: webView)
                }
            }
        }

        if host.window != nil && host.bounds.width > 0 {
            performLoadIfNeeded()
        } else {
            coordinator.needsReloadOnAttach = true
        }
    }

    private static func loadContentIfNeeded(_ content: Content, into webView: WKWebView, coordinator: Coordinator) {
        if !coordinator.needsReloadOnAttach,
           coordinator.hasCompletedInitialPaint,
           case let .stagedRawHTML(_, prevURL) = coordinator.lastContent,
           case let .webArchive(waURL, newURL, _) = content,
           waURL.lastPathComponent == "web_fallback.html",
           prevURL == newURL {
            coordinator.lastContent = content
            coordinator.currentWebArchiveURL = waURL
            if let onFirstPaint = coordinator.onFirstPaint {
                Task { @MainActor in onFirstPaint() }
            }
            return
        }
        if !coordinator.needsReloadOnAttach && coordinator.lastContent == content {
            if coordinator.hasCompletedInitialPaint {
                verifyLiveDOMOrReload(content, in: webView, coordinator: coordinator)
                if let onFirstPaint = coordinator.onFirstPaint {
                    Task { @MainActor in onFirstPaint() }
                }
                return
            }
            if webView.isLoading { return }
        }
        coordinator.prepareForNewLoad(content)

        switch content {
        case let .readerHTML(html, baseDirectory, _):
            loadReaderHTML(html, baseDirectory: baseDirectory, into: webView, coordinator: coordinator)
        case let .webArchive(fileURL, originalURL, _):
            coordinator.currentBaseDirectory = nil; coordinator.currentRenderedFileURL = nil
            coordinator.currentWebArchiveURL = fileURL; coordinator.currentOriginalURL = originalURL; coordinator.currentLiveURL = nil
            if fileURL.pathExtension.lowercased() == "html",
               let htmlData = try? Data(contentsOf: fileURL),
               let html = String(bytes: htmlData, encoding: .utf8) ?? String(bytes: htmlData, encoding: .isoLatin1),
               !html.isEmpty {
                webView.loadHTMLString(html, baseURL: originalURL)
            } else if let data = try? Data(contentsOf: fileURL), data.count >= 256 {
                webView.load(data, mimeType: "application/x-webarchive", characterEncodingName: "utf-8", baseURL: originalURL)
            } else if let onFirstPaint = coordinator.onFirstPaint {
                coordinator.hasCompletedInitialPaint = true
                Task { @MainActor in onFirstPaint() }
            }
        case let .stagedRawHTML(fileURL, originalURL):
            coordinator.currentBaseDirectory = nil; coordinator.currentRenderedFileURL = nil
            coordinator.currentWebArchiveURL = fileURL; coordinator.currentOriginalURL = originalURL; coordinator.currentLiveURL = nil
            if let htmlData = try? Data(contentsOf: fileURL),
               let html = String(bytes: htmlData, encoding: .utf8) ?? String(bytes: htmlData, encoding: .isoLatin1),
               !html.isEmpty {
                webView.loadHTMLString(html, baseURL: originalURL)
            } else if let onFirstPaint = coordinator.onFirstPaint {
                coordinator.hasCompletedInitialPaint = true
                Task { @MainActor in onFirstPaint() }
            }
        case let .liveURL(url):
            coordinator.currentBaseDirectory = nil; coordinator.currentRenderedFileURL = nil
            coordinator.currentWebArchiveURL = nil; coordinator.currentOriginalURL = nil; coordinator.currentLiveURL = url
            webView.load(URLRequest(url: url))
        }
    }

    private static func loadReaderHTML(_ html: String, baseDirectory: URL, into webView: WKWebView, coordinator: Coordinator) {
        coordinator.currentBaseDirectory = baseDirectory; coordinator.currentWebArchiveURL = nil
        coordinator.currentOriginalURL = nil; coordinator.currentLiveURL = nil; coordinator.fallbackHTML = html
        let renderedURL = baseDirectory.appendingPathComponent("reader_rendered.html")
        coordinator.currentRenderedFileURL = renderedURL
        let data = Data(html.utf8)
        let existing = try? Data(contentsOf: renderedURL)
        if existing == data || (try? data.write(to: renderedURL, options: .atomic)) != nil {
            webView.loadFileURL(renderedURL, allowingReadAccessTo: baseDirectory)
        } else {
            coordinator.didAttemptInlineFallback = true
            webView.loadHTMLString(html, baseURL: baseDirectory)
        }
    }

    private static func verifyLiveDOMOrReload(_ content: Content, in webView: WKWebView, coordinator: Coordinator) {
        if case .liveURL = content { return }
        guard !coordinator.isVerifyingDOM, coordinator.domReloadRetries < 2 else { return }
        coordinator.isVerifyingDOM = true
        let probe = "Boolean(document.body && (document.body.innerText.trim().length > 0 || document.querySelectorAll('img,video,svg,canvas').length > 0))"
        webView.evaluateJavaScript(probe) { result, error in
            Task { @MainActor in
                coordinator.isVerifyingDOM = false
                let hasContent = (result as? Bool) ?? false
                if error != nil || !hasContent {
                    coordinator.domReloadRetries += 1
                    if case let .readerHTML(html, baseDir, _) = content, !coordinator.didAttemptInlineFallback {
                        coordinator.didAttemptInlineFallback = true
                        webView.loadHTMLString(html, baseURL: baseDir)
                    } else {
                        coordinator.needsReloadOnAttach = true
                        loadContentIfNeeded(content, into: webView, coordinator: coordinator)
                    }
                }
            }
        }
    }

    private func resolveEntry(fallbackCoordinator: Coordinator) -> ReaderWebViewPool.Entry {
        let slot: ReaderWebViewSlot
        switch content {
        case .readerHTML: slot = .reader
        case .webArchive, .stagedRawHTML: slot = .webArchive
        case .liveURL: slot = .liveWeb
        }
        if let poolKey {
            return ReaderWebViewPool.shared.acquire(for: poolKey) {
                let coordinator = Coordinator(onLinkTapped: onLinkTapped, onImageTapped: onImageTapped)
                let webView = Self.makeWebView(coordinator: coordinator, slot: slot)
                return ReaderWebViewPool.Entry(webView: webView, coordinator: coordinator)
            }
        }
        if let unpooled = fallbackCoordinator.unpooledEntry { return unpooled }
        let webView = Self.makeWebView(coordinator: fallbackCoordinator, slot: slot)
        let entry = ReaderWebViewPool.Entry(webView: webView, coordinator: fallbackCoordinator)
        fallbackCoordinator.unpooledEntry = entry
        return entry
    }

    private func applyVisualState(to webView: WKWebView) {
        webView.backgroundColor = backgroundColor
        webView.scrollView.backgroundColor = backgroundColor
        if webView.scrollView.contentInset.bottom != extraBottomInset {
            webView.scrollView.contentInset.bottom = extraBottomInset
            webView.scrollView.verticalScrollIndicatorInsets.bottom = extraBottomInset
        }
    }

    private static func makeWebView(coordinator: Coordinator, slot: ReaderWebViewSlot) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        switch slot {
        case .webArchive:
            config.defaultWebpagePreferences.allowsContentJavaScript = false
        case .reader:
            let handler = WeakMessageHandler(delegate: coordinator)
            config.userContentController.add(handler, name: ReaderWebViewScripts.imageTapHandlerName)
            config.userContentController.add(handler, name: ReaderWebViewScripts.selectionChangeHandlerName)
            config.userContentController.addUserScript(
                WKUserScript(source: ReaderWebViewScripts.readerBridgeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
            )
            config.userContentController.addUserScript(
                WKUserScript(source: ReaderWebViewScripts.findInPageScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
            )
        case .liveWeb:
            config.defaultWebpagePreferences.allowsContentJavaScript = true
            config.userContentController.addUserScript(
                WKUserScript(source: ReaderWebViewScripts.findInPageScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
            )
        }
        let frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let webView: WKWebView = slot == .reader
            ? ReaderWKWebView(frame: frame, configuration: config)
            : WKWebView(frame: frame, configuration: config)
        webView.isOpaque = slot == .liveWeb
        webView.backgroundColor = slot == .liveWeb ? .systemBackground : .clear
        webView.scrollView.backgroundColor = slot == .liveWeb ? .systemBackground : .clear
        webView.allowsBackForwardNavigationGestures = false
        webView.navigationDelegate = coordinator
        if slot == .reader {
            coordinator.observeScrollProgress(on: webView.scrollView)
        }
        return webView
    }
}

extension OfflineHTMLWebView {
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var lastContent: Content?
        var lastBodyKey: String = ""
        var lastThemeCSS: String?
        var lastAppliedHighlights: [String] = []
        var pendingHighlightQuotes: [String] = []
        var pendingHighlightScrollQuote: String?
        weak var readerWebView: ReaderWKWebView?
        var hasCompletedInitialPaint = false
        var needsReloadOnAttach = false
        var didRestoreInitialScroll = false
        var isVerifyingDOM = false
        var initialScrollProgress: Double = 0
        var currentBaseDirectory: URL?
        var currentRenderedFileURL: URL?
        var currentWebArchiveURL: URL?
        var currentOriginalURL: URL?
        var currentLiveURL: URL?
        var fallbackHTML: String?
        var didAttemptInlineFallback = false
        var domReloadRetries = 0
        var processTerminateRetries = 0
        var unpooledEntry: ReaderWebViewPool.Entry?
        var scrollObservation: NSKeyValueObservation?
        var lastReportedScrollProgress: Double = -1
        var onLinkTapped: ((URL) -> Void)?
        var onImageTapped: ((ExpandedImageItem) -> Void)?
        var onScrollProgressChanged: ((Double) -> Void)?
        var onDidScrollToHighlight: (() -> Void)?
        var onFirstPaint: (() -> Void)?

        init(onLinkTapped: ((URL) -> Void)?, onImageTapped: ((ExpandedImageItem) -> Void)?) {
            self.onLinkTapped = onLinkTapped
            self.onImageTapped = onImageTapped
        }

        func observeScrollProgress(on scrollView: UIScrollView) {
            scrollObservation?.invalidate()
            scrollObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] sv, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.hasCompletedInitialPaint else { return }
                    let topInset = sv.adjustedContentInset.top
                    let bottomInset = sv.adjustedContentInset.bottom
                    let scrollable = sv.contentSize.height + topInset + bottomInset - sv.bounds.height
                    guard scrollable > 10 else {
                        if self.lastReportedScrollProgress != 0 {
                            self.lastReportedScrollProgress = 0
                            self.onScrollProgressChanged?(0)
                        }
                        return
                    }
                    let raw = (sv.contentOffset.y + topInset) / scrollable
                    let progress = min(1.0, max(0.0, Double(raw)))
                    if abs(progress - self.lastReportedScrollProgress) >= 0.002 || progress == 0 || progress == 1 {
                        self.lastReportedScrollProgress = progress
                        self.onScrollProgressChanged?(progress)
                    }
                }
            }
        }

        func prepareForNewLoad(_ content: Content) {
            needsReloadOnAttach = false
            lastContent = content
            if case let .readerHTML(_, _, bodyKey) = content { lastBodyKey = bodyKey } else { lastBodyKey = "" }
            lastAppliedHighlights = []
            lastReportedScrollProgress = -1
            hasCompletedInitialPaint = false
            didRestoreInitialScroll = false
            fallbackHTML = nil
            didAttemptInlineFallback = false
            domReloadRetries = 0
        }

        func handleLiveCSSUpdateIfPossible(content: Content, themeCSS: String?, webView: WKWebView) -> Bool {
            guard case let .readerHTML(_, _, bodyKey) = content,
                  !bodyKey.isEmpty, bodyKey == lastBodyKey,
                  hasCompletedInitialPaint, !needsReloadOnAttach,
                  let themeCSS else { return false }
            lastContent = content
            if lastThemeCSS != themeCSS {
                lastThemeCSS = themeCSS
                if let encoded = try? JSONEncoder().encode(themeCSS),
                   let literal = String(data: encoded, encoding: .utf8) {
                    webView.evaluateJavaScript("window.__tbUpdateThemeCSS && window.__tbUpdateThemeCSS(\(literal))")
                }
            }
            if let onFirstPaint { Task { @MainActor in onFirstPaint() } }
            return true
        }

        func syncHighlightsIfNeeded(_ quotes: [String], in webView: WKWebView) {
            guard hasCompletedInitialPaint else { return }
            var merged = quotes
            if let target = pendingHighlightScrollQuote, !target.isEmpty, !merged.contains(target) {
                merged.append(target)
            }
            guard merged != lastAppliedHighlights else { return }
            lastAppliedHighlights = merged
            guard let data = try? JSONEncoder().encode(merged),
                  let json = String(data: data, encoding: .utf8) else { return }
            webView.evaluateJavaScript("window.__tbApplyHighlights && window.__tbApplyHighlights(\(json))")
        }

        func scrollToPendingHighlightIfReady(in webView: WKWebView, isFreshLoad: Bool, fallbackRestoreScroll: Bool) {
            guard hasCompletedInitialPaint, let target = pendingHighlightScrollQuote, !target.isEmpty else { return }
            let capturedProgress = initialScrollProgress
            pendingHighlightScrollQuote = nil
            var mergedQuotes = pendingHighlightQuotes
            if !mergedQuotes.contains(target) { mergedQuotes.append(target) }
            lastAppliedHighlights = mergedQuotes

            guard let quotesData = try? JSONEncoder().encode(mergedQuotes),
                  let quotesJSON = String(data: quotesData, encoding: .utf8),
                  let targetData = try? JSONEncoder().encode(target),
                  let targetLiteral = String(data: targetData, encoding: .utf8) else {
                if fallbackRestoreScroll && capturedProgress > 0.01 {
                    webView.evaluateJavaScript("window.__tbRestoreScroll && window.__tbRestoreScroll(\(capturedProgress))")
                }
                onDidScrollToHighlight?()
                return
            }

            let instantFlag = isFreshLoad ? "true" : "false"
            let script = """
            (function() {
              if (window.__tbApplyHighlights) { window.__tbApplyHighlights(\(quotesJSON)); }
              return window.__tbScrollToHighlight ? window.__tbScrollToHighlight(\(targetLiteral), \(instantFlag)) : false;
            })();
            """
            Task { @MainActor [weak self, weak webView] in
                guard let webView else { return }
                let result = try? await webView.evaluateJavaScript(script)
                let matched = (result as? Bool) ?? false
                if !matched && fallbackRestoreScroll && capturedProgress > 0.01 {
                    _ = try? await webView.evaluateJavaScript("window.__tbRestoreScroll && window.__tbRestoreScroll(\(capturedProgress))")
                }
                self?.onDidScrollToHighlight?()
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == ReaderWebViewScripts.selectionChangeHandlerName,
               let dict = message.body as? [String: String],
               let text = dict["text"] {
                readerWebView?.recordSelection(text)
                return
            }
            if message.name == ReaderWebViewScripts.scrollProgressHandlerName,
               let dict = message.body as? [String: Any],
               let progress = dict["progress"] as? Double {
                onScrollProgressChanged?(progress)
                return
            }
            guard message.name == ReaderWebViewScripts.imageTapHandlerName,
                  let dict = message.body as? [String: String],
                  let src = dict["src"], !src.isEmpty,
                  let baseDir = currentBaseDirectory else { return }
            let fileURL = baseDir.appendingPathComponent(src)
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
            onImageTapped?(ExpandedImageItem(fileURL: fileURL, altText: dict["alt"], caption: dict["caption"]))
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            if currentLiveURL != nil { onFirstPaint?() }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if !didAttemptInlineFallback, let html = fallbackHTML {
                let probe = "Boolean(document.body && (document.body.innerText.trim().length > 0 || document.querySelectorAll('img,video,svg,canvas').length > 0))"
                webView.evaluateJavaScript(probe) { [weak self, weak webView] result, _ in
                    Task { @MainActor in
                        guard let self, let webView else { return }
                        if (result as? Bool) == false, !self.didAttemptInlineFallback {
                            self.didAttemptInlineFallback = true
                            webView.loadHTMLString(html, baseURL: self.currentBaseDirectory)
                            return
                        }
                        self.finishInitialPaint(in: webView)
                    }
                }
                return
            }
            finishInitialPaint(in: webView)
        }

        private func finishInitialPaint(in webView: WKWebView) {
            hasCompletedInitialPaint = true
            processTerminateRetries = 0
            lastAppliedHighlights = []
            if let target = pendingHighlightScrollQuote, !target.isEmpty {
                didRestoreInitialScroll = true
                scrollToPendingHighlightIfReady(in: webView, isFreshLoad: true, fallbackRestoreScroll: true)
            } else {
                syncHighlightsIfNeeded(pendingHighlightQuotes, in: webView)
                if !didRestoreInitialScroll && initialScrollProgress > 0.01 {
                    didRestoreInitialScroll = true
                    webView.evaluateJavaScript("window.__tbRestoreScroll && window.__tbRestoreScroll(\(initialScrollProgress))")
                }
            }
            onFirstPaint?()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { recoverOrReveal(webView: webView, error: error) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { recoverOrReveal(webView: webView, error: error) }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            hasCompletedInitialPaint = false; needsReloadOnAttach = true; lastContent = nil
            guard webView.window != nil, processTerminateRetries < 2 else { return }
            processTerminateRetries += 1
            if let fileURL = currentRenderedFileURL, let baseDir = currentBaseDirectory {
                webView.loadFileURL(fileURL, allowingReadAccessTo: baseDir)
            } else if let html = fallbackHTML {
                webView.loadHTMLString(html, baseURL: currentBaseDirectory)
            } else if let waURL = currentWebArchiveURL, let originalURL = currentOriginalURL {
                if waURL.pathExtension.lowercased() == "html",
                   let htmlData = try? Data(contentsOf: waURL),
                   let html = String(bytes: htmlData, encoding: .utf8) ?? String(bytes: htmlData, encoding: .isoLatin1) {
                    webView.loadHTMLString(html, baseURL: originalURL)
                } else if let data = try? Data(contentsOf: waURL), data.count >= 256 {
                    webView.load(data, mimeType: "application/x-webarchive", characterEncodingName: "utf-8", baseURL: originalURL)
                }
            } else if let liveURL = currentLiveURL {
                webView.load(URLRequest(url: liveURL))
            }
        }

        private func recoverOrReveal(webView: WKWebView, error: Error) {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
            if !didAttemptInlineFallback, let html = fallbackHTML {
                didAttemptInlineFallback = true
                webView.loadHTMLString(html, baseURL: currentBaseDirectory)
                return
            }
            hasCompletedInitialPaint = true
            onFirstPaint?()
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            if navigationAction.navigationType == .linkActivated,
               let url = navigationAction.request.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                onLinkTapped?(url)
                return .cancel
            }
            return .allow
        }
    }
}

private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?
    init(delegate: WKScriptMessageHandler) { self.delegate = delegate }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}
