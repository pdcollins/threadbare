import SwiftUI
import UIKit
import WebKit

struct ReaderWebViewPoolKey: Hashable, Sendable {
    let storyID: Int
    let isWebArchive: Bool
}

/// Keeps a small LRU pool of warm `WKWebView` instances keyed by `(storyID, isWebArchive)` so:
/// - Reader and Web views are 100% isolated (Web JS/archives can never bleed into or overwrite Reader).
/// - Folding/unfolding iPhone Duo reparents the live rendered `WKWebView` on Frame 0 (zero black screen, preserves scroll).
/// - Switching back and forth between recently read articles renders instantaneously with zero flash.
@MainActor
final class ReaderWebViewPool {
    static let shared = ReaderWebViewPool()

    final class Entry {
        let webView: WKWebView
        let coordinator: OfflineHTMLWebView.Coordinator

        init(webView: WKWebView, coordinator: OfflineHTMLWebView.Coordinator) {
            self.webView = webView
            self.coordinator = coordinator
        }
    }

    private var entries: [ReaderWebViewPoolKey: Entry] = [:]
    private var accessOrder: [ReaderWebViewPoolKey] = []
    private let maxEntries = 3
    /// Tracks the currently visible `(storyID, mode)` across fold/unfold transitions so reparenting
    /// the same open article stays instant, while cleared whenever switching stories or Reader/Web modes.
    public var activeVisibleRenderKey: String?

    func acquire(for key: ReaderWebViewPoolKey, makeEntry: () -> Entry) -> Entry {
        if let existing = entries[key] { touch(key); return existing }
        let created = makeEntry()
        entries[key] = created; touch(key); evictIfNeeded()
        return created
    }

    func invalidate(for storyID: Int) {
        for isWebArchive in [false, true] {
            let key = ReaderWebViewPoolKey(storyID: storyID, isWebArchive: isWebArchive)
            if let removed = entries.removeValue(forKey: key) {
                removed.webView.stopLoading()
                removed.webView.removeFromSuperview()
            }
            accessOrder.removeAll { $0 == key }
        }
    }

    private func touch(_ key: ReaderWebViewPoolKey) {
        accessOrder.removeAll { $0 == key }
        accessOrder.append(key)
    }

    private func evictIfNeeded() {
        while accessOrder.count > maxEntries {
            let oldest = accessOrder.removeFirst()
            if let removed = entries.removeValue(forKey: oldest) {
                removed.webView.removeFromSuperview()
            }
        }
    }
}

/// Lightweight container that hosts and reparents a pooled `WKWebView` without tearing down WebContent.
final class WebViewHostContainerView: UIView {
    weak var hostedWebView: WKWebView?
    var onReadyInWindow: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil && bounds.width > 0 { onReadyInWindow?() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if window != nil && bounds.width > 0 { onReadyInWindow?() }
    }

    func attach(_ webView: WKWebView) {
        guard hostedWebView !== webView || webView.superview !== self else { return }
        for existing in subviews where existing !== webView {
            existing.removeFromSuperview()
        }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        hostedWebView = webView
        setNeedsLayout()
        layoutIfNeeded()
    }
}

/// Renders either:
/// - Offline `.webarchive` files (full-page fidelity), OR
/// - Local Reader Mode HTML via `loadFileURL(_:allowingReadAccessTo:)` so WebKit's sandboxed
///   WebContent process has explicit read access to local images in Airplane Mode.
/// When `poolKey` is set (main article reader), reuses warm `WKWebView` instances across fold/unfold
/// and recent article switches for instant Frame-0 rendering with zero black screen.
struct OfflineHTMLWebView: UIViewRepresentable {
    enum Content: Equatable {
        case readerHTML(html: String, baseDirectory: URL)
        case webArchive(fileURL: URL, originalURL: URL)
    }

    let content: Content
    var poolKey: ReaderWebViewPoolKey?
    var backgroundColor: UIColor = .systemBackground
    var onLinkTapped: ((URL) -> Void)?
    var onImageTapped: ((ExpandedImageItem) -> Void)?
    var onFirstPaint: (() -> Void)?

    private static let imageTapHandlerName = "threadbareImageTap"

    private static let imageTapScript = """
    document.addEventListener('click', function(event) {
        const img = event.target.closest('img');
        if (!img) { return; }
        const src = img.getAttribute('src') || '';
        if (!src || src.startsWith('http://') || src.startsWith('https://')) { return; }
        event.preventDefault();
        event.stopPropagation();
        const figure = img.closest('figure');
        const figcaption = figure ? figure.querySelector('figcaption') : null;
        window.webkit.messageHandlers.threadbareImageTap.postMessage({
            src: src,
            alt: img.getAttribute('alt') || '',
            caption: figcaption ? figcaption.innerText.trim() : ''
        });
    }, true);
    """

    func makeCoordinator() -> Coordinator {
        Coordinator(onLinkTapped: onLinkTapped, onImageTapped: onImageTapped)
    }

    func makeUIView(context: Context) -> WebViewHostContainerView {
        let host = WebViewHostContainerView()
        host.backgroundColor = backgroundColor
        let entry = resolveEntry(fallbackCoordinator: context.coordinator)
        applyBackground(backgroundColor, to: entry.webView)
        host.attach(entry.webView)
        return host
    }

    func updateUIView(_ host: WebViewHostContainerView, context: Context) {
        host.backgroundColor = backgroundColor
        let entry = resolveEntry(fallbackCoordinator: context.coordinator)
        applyBackground(backgroundColor, to: entry.webView)
        host.attach(entry.webView)

        let coordinator = entry.coordinator
        coordinator.onLinkTapped = onLinkTapped
        coordinator.onImageTapped = onImageTapped
        coordinator.onFirstPaint = onFirstPaint

        let performLoadIfNeeded: () -> Void = { [weak webView = entry.webView] in
            guard let webView else { return }
            Self.loadContentIfNeeded(content, into: webView, coordinator: coordinator)
        }
        host.onReadyInWindow = { [weak webView = entry.webView] in
            guard let webView else { return }
            if coordinator.needsReloadOnAttach || coordinator.lastContent != content {
                Self.loadContentIfNeeded(content, into: webView, coordinator: coordinator)
            } else if coordinator.hasCompletedInitialPaint {
                Self.verifyLiveDOMOrReload(content, in: webView, coordinator: coordinator)
            }
        }

        if host.window != nil && host.bounds.width > 0 {
            performLoadIfNeeded()
        } else {
            // Defer initial load until the host view has a live window & non-zero frame so WebKit
            // never commits an empty 0x0 black backing tile.
            coordinator.needsReloadOnAttach = true
        }
    }

    private static func loadContentIfNeeded(_ content: Content, into webView: WKWebView, coordinator: Coordinator) {
        if !coordinator.needsReloadOnAttach && coordinator.lastContent == content {
            if coordinator.hasCompletedInitialPaint {
                verifyLiveDOMOrReload(content, in: webView, coordinator: coordinator)
                if let onFirstPaint = coordinator.onFirstPaint {
                    Task { @MainActor in onFirstPaint() }
                }
                return
            }
            if webView.isLoading {
                return
            }
        }
        coordinator.needsReloadOnAttach = false
        coordinator.lastContent = content
        coordinator.hasCompletedInitialPaint = false
        coordinator.fallbackHTML = nil

        switch content {
        case let .readerHTML(html, baseDirectory):
            coordinator.currentBaseDirectory = baseDirectory
            coordinator.fallbackHTML = html
            let renderedURL = baseDirectory.appendingPathComponent("reader_rendered.html")
            coordinator.currentRenderedFileURL = renderedURL
            let data = Data(html.utf8)
            let existing = try? Data(contentsOf: renderedURL)
            if existing == data || (try? data.write(to: renderedURL, options: .atomic)) != nil {
                webView.loadFileURL(renderedURL, allowingReadAccessTo: baseDirectory)
            } else {
                webView.loadHTMLString(html, baseURL: baseDirectory)
            }
        case let .webArchive(fileURL, originalURL):
            coordinator.currentBaseDirectory = nil
            coordinator.currentRenderedFileURL = nil
            if let data = try? Data(contentsOf: fileURL) {
                webView.load(
                    data,
                    mimeType: "application/x-webarchive",
                    characterEncodingName: "utf-8",
                    baseURL: originalURL
                )
            } else if let onFirstPaint = coordinator.onFirstPaint {
                coordinator.hasCompletedInitialPaint = true
                Task { @MainActor in onFirstPaint() }
            }
        }
    }

    /// Detects jetsamed / blank WebContent processes on pooled `WKWebView`s and reloads transparently.
    private static func verifyLiveDOMOrReload(_ content: Content, in webView: WKWebView, coordinator: Coordinator) {
        guard !coordinator.isVerifyingDOM else { return }
        coordinator.isVerifyingDOM = true
        let probe = "Boolean(document.body && (document.body.innerText.trim().length > 0 || document.querySelectorAll('img,video').length > 0))"
        webView.evaluateJavaScript(probe) { result, error in
            Task { @MainActor in
                coordinator.isVerifyingDOM = false
                let hasContent = (result as? Bool) ?? false
                if error != nil || !hasContent {
                    coordinator.needsReloadOnAttach = true
                    loadContentIfNeeded(content, into: webView, coordinator: coordinator)
                }
            }
        }
    }

    private func resolveEntry(fallbackCoordinator: Coordinator) -> ReaderWebViewPool.Entry {
        let isWebArchive: Bool
        if case .webArchive = content { isWebArchive = true } else { isWebArchive = false }
        if let poolKey {
            return ReaderWebViewPool.shared.acquire(for: poolKey) {
                let coordinator = Coordinator(onLinkTapped: onLinkTapped, onImageTapped: onImageTapped)
                let webView = Self.makeWebView(coordinator: coordinator, isWebArchive: isWebArchive)
                return ReaderWebViewPool.Entry(webView: webView, coordinator: coordinator)
            }
        }
        if let unpooled = fallbackCoordinator.unpooledEntry {
            return unpooled
        }
        let webView = Self.makeWebView(coordinator: fallbackCoordinator, isWebArchive: isWebArchive)
        let entry = ReaderWebViewPool.Entry(webView: webView, coordinator: fallbackCoordinator)
        fallbackCoordinator.unpooledEntry = entry
        return entry
    }

    private func applyBackground(_ color: UIColor, to webView: WKWebView) {
        webView.backgroundColor = color
        webView.scrollView.backgroundColor = color
    }

    private static func makeWebView(coordinator: Coordinator, isWebArchive: Bool) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        if isWebArchive {
            // Keep offline WebArchives static so archived anti-adblock overlays/redirects cannot hijack the page.
            config.defaultWebpagePreferences.allowsContentJavaScript = false
        } else {
            config.userContentController.add(WeakMessageHandler(delegate: coordinator), name: imageTapHandlerName)
            config.userContentController.addUserScript(
                WKUserScript(source: imageTapScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
            )
        }
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.allowsBackForwardNavigationGestures = false
        webView.navigationDelegate = coordinator
        return webView
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var lastContent: Content?
        var hasCompletedInitialPaint = false
        var needsReloadOnAttach = false
        var isVerifyingDOM = false
        var currentBaseDirectory: URL?
        var currentRenderedFileURL: URL?
        var fallbackHTML: String?
        var didAttemptInlineFallback = false
        var processTerminateRetries = 0
        var unpooledEntry: ReaderWebViewPool.Entry?
        var onLinkTapped: ((URL) -> Void)?
        var onImageTapped: ((ExpandedImageItem) -> Void)?
        var onFirstPaint: (() -> Void)?

        init(onLinkTapped: ((URL) -> Void)?, onImageTapped: ((ExpandedImageItem) -> Void)?) {
            self.onLinkTapped = onLinkTapped
            self.onImageTapped = onImageTapped
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == OfflineHTMLWebView.imageTapHandlerName,
                  let dict = message.body as? [String: String],
                  let src = dict["src"],
                  !src.isEmpty,
                  let baseDir = currentBaseDirectory else { return }

            let fileURL = baseDir.appendingPathComponent(src)
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let item = ExpandedImageItem(fileURL: fileURL, altText: dict["alt"], caption: dict["caption"])
        onImageTapped?(item)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        hasCompletedInitialPaint = true; didAttemptInlineFallback = false; processTerminateRetries = 0; onFirstPaint?()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { recoverOrReveal(webView: webView, error: error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { recoverOrReveal(webView: webView, error: error) }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            hasCompletedInitialPaint = false
            needsReloadOnAttach = true
            lastContent = nil
            guard webView.window != nil, processTerminateRetries < 2 else { return }
            processTerminateRetries += 1
            if let fileURL = currentRenderedFileURL, let baseDir = currentBaseDirectory {
                webView.loadFileURL(fileURL, allowingReadAccessTo: baseDir)
            } else if let html = fallbackHTML {
                webView.loadHTMLString(html, baseURL: currentBaseDirectory)
            }
        }

        private func recoverOrReveal(webView: WKWebView, error: Error) {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            if !didAttemptInlineFallback, let html = fallbackHTML {
                didAttemptInlineFallback = true
                webView.loadHTMLString(html, baseURL: currentBaseDirectory)
                return
            }
            hasCompletedInitialPaint = true
            onFirstPaint?()
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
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

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}
