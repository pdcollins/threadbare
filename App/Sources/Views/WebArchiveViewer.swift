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
        let resolved = resolveWebView(fallbackCoordinator: context.coordinator)
        applyVisualState(to: resolved.webView)
        host.attach(resolved.webView)
        return host
    }

    func updateUIView(_ host: WebViewHostContainerView, context: Context) {
        host.backgroundColor = backgroundColor
        let resolved = resolveWebView(fallbackCoordinator: context.coordinator)
        applyVisualState(to: resolved.webView)
        host.attach(resolved.webView)
        syncCoordinatorCallbacks(resolved.coordinator, webView: resolved.webView)

        if resolved.coordinator.handleLiveCSSUpdateIfPossible(content: content, themeCSS: themeCSS, webView: resolved.webView) {
            syncHighlightsOrScroll(coordinator: resolved.coordinator, webView: resolved.webView)
            return
        }

        configureHostAttachAndLoad(host: host, webView: resolved.webView, coordinator: resolved.coordinator)
    }

    static func dismantleUIView(_ host: WebViewHostContainerView, coordinator: Coordinator) {
        host.onReadyInWindow = nil
        coordinator.teardownUnpooledWebView()
    }
}

private extension OfflineHTMLWebView {
    func syncCoordinatorCallbacks(_ coordinator: Coordinator, webView: WKWebView) {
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
        if let readerWebView = webView as? ReaderWKWebView {
            readerWebView.onHighlightSelection = onHighlightSelection
            coordinator.readerWebView = readerWebView
        }
        findController?.bind(to: webView)
    }

    func syncHighlightsOrScroll(coordinator: Coordinator, webView: WKWebView) {
        if coordinator.pendingHighlightScrollQuote != nil {
            coordinator.scrollToPendingHighlightIfReady(in: webView, isFreshLoad: false, fallbackRestoreScroll: false)
        } else {
            coordinator.syncHighlightsIfNeeded(savedHighlightQuotes, in: webView)
        }
    }

    func configureHostAttachAndLoad(
        host: WebViewHostContainerView,
        webView: WKWebView,
        coordinator: Coordinator
    ) {
        let quotes = savedHighlightQuotes
        host.onReadyInWindow = { [weak webView] in
            guard let webView else { return }
            if coordinator.needsReloadOnAttach || coordinator.lastContent != content {
                Self.loadContentIfNeeded(content, into: webView, coordinator: coordinator)
            } else if coordinator.hasCompletedInitialPaint {
                Self.verifyLiveDOMOrReload(content, in: webView, coordinator: coordinator)
                if coordinator.pendingHighlightScrollQuote != nil {
                    coordinator.scrollToPendingHighlightIfReady(in: webView, isFreshLoad: false, fallbackRestoreScroll: false)
                } else {
                    coordinator.syncHighlightsIfNeeded(quotes, in: webView)
                }
            }
        }

        if host.window != nil && host.bounds.width > 0 {
            Self.loadContentIfNeeded(content, into: webView, coordinator: coordinator)
            if coordinator.hasCompletedInitialPaint {
                syncHighlightsOrScroll(coordinator: coordinator, webView: webView)
            }
        } else {
            coordinator.needsReloadOnAttach = true
        }
    }

    func resolveWebView(fallbackCoordinator: Coordinator) -> (webView: WKWebView, coordinator: Coordinator) {
        let slot: ReaderWebViewSlot
        switch content {
        case .readerHTML: slot = .reader
        case .webArchive, .stagedRawHTML: slot = .webArchive
        case .liveURL: slot = .liveWeb
        }
        if let poolKey {
            let entry = ReaderWebViewPool.shared.acquire(for: poolKey) {
                let coordinator = Coordinator(onLinkTapped: onLinkTapped, onImageTapped: onImageTapped)
                let webView = Self.makeWebView(coordinator: coordinator, slot: slot)
                return ReaderWebViewPool.Entry(webView: webView, coordinator: coordinator)
            }
            return (entry.webView, entry.coordinator)
        }
        if let existing = fallbackCoordinator.unpooledWebView {
            return (existing, fallbackCoordinator)
        }
        let webView = Self.makeWebView(coordinator: fallbackCoordinator, slot: slot)
        fallbackCoordinator.unpooledWebView = webView
        return (webView, fallbackCoordinator)
    }

    func applyVisualState(to webView: WKWebView) {
        webView.backgroundColor = backgroundColor
        webView.scrollView.backgroundColor = backgroundColor
        if webView.scrollView.contentInset.bottom != extraBottomInset {
            webView.scrollView.contentInset.bottom = extraBottomInset
            webView.scrollView.verticalScrollIndicatorInsets.bottom = extraBottomInset
        }
    }

    static func makeWebView(coordinator: Coordinator, slot: ReaderWebViewSlot) -> WKWebView {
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
    static func loadContentIfNeeded(_ content: Content, into webView: WKWebView, coordinator: Coordinator) {
        if canReuseDisplayedWebContent(newContent: content, coordinator: coordinator) {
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
        coordinator.prepareForNewLoad(content, webView: webView)
        dispatchContentLoad(content, into: webView, coordinator: coordinator)
    }

    /// Prevents snapping back to the top of an already-painted Web view when a subsequent phase
    /// upgrades `raw.html` → `web_fallback.html` → `page.webarchive` (or updates archive metadata)
    /// for the same page while the user is actively reading.
    private static func canReuseDisplayedWebContent(newContent: Content, coordinator: Coordinator) -> Bool {
        guard !coordinator.needsReloadOnAttach,
              coordinator.hasCompletedInitialPaint,
              let previous = coordinator.lastContent else { return false }

        let prevURL: URL
        switch previous {
        case let .stagedRawHTML(_, url), let .webArchive(_, url, _): prevURL = url
        case .readerHTML, .liveURL: return false
        }

        let newFileURL: URL
        let newURL: URL
        switch newContent {
        case let .stagedRawHTML(fileURL, url), let .webArchive(fileURL, url, _):
            newFileURL = fileURL
            newURL = url
        case .readerHTML, .liveURL: return false
        }

        guard prevURL == newURL else { return false }
        coordinator.lastContent = newContent
        coordinator.currentWebArchiveURL = newFileURL
        if let onFirstPaint = coordinator.onFirstPaint {
            Task { @MainActor in onFirstPaint() }
        }
        return true
    }

    private static func dispatchContentLoad(_ content: Content, into webView: WKWebView, coordinator: Coordinator) {
        switch content {
        case let .readerHTML(html, baseDirectory, _):
            loadReaderHTML(html, baseDirectory: baseDirectory, into: webView, coordinator: coordinator)
        case let .webArchive(fileURL, originalURL, _):
            loadWebArchiveFile(fileURL, originalURL: originalURL, into: webView, coordinator: coordinator)
        case let .stagedRawHTML(fileURL, originalURL):
            loadStagedRawHTML(fileURL, originalURL: originalURL, into: webView, coordinator: coordinator)
        case let .liveURL(url):
            coordinator.currentBaseDirectory = nil; coordinator.currentRenderedFileURL = nil
            coordinator.currentWebArchiveURL = nil; coordinator.currentOriginalURL = nil; coordinator.currentLiveURL = url
            webView.load(URLRequest(url: url))
        }
    }

    private static func loadWebArchiveFile(_ fileURL: URL, originalURL: URL, into webView: WKWebView, coordinator: Coordinator) {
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
    }

    private static func loadStagedRawHTML(_ fileURL: URL, originalURL: URL, into webView: WKWebView, coordinator: Coordinator) {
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

    static func verifyLiveDOMOrReload(_ content: Content, in webView: WKWebView, coordinator: Coordinator) {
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
}

private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?
    init(delegate: WKScriptMessageHandler) { self.delegate = delegate }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}
