import SwiftUI
import WebKit

/// Renders either:
/// - Offline `.webarchive` files (full-page fidelity), OR
/// - Local Reader Mode HTML via `loadFileURL(_:allowingReadAccessTo:)` so WebKit's sandboxed
///   WebContent process has explicit read access to local images in Airplane Mode.
/// Deduplicates `updateUIView` loads via `Coordinator`, intercepts external link taps,
/// and bridges `<img>` taps to Threadbare's full-screen zoomable `ImageLightboxView`.
struct OfflineHTMLWebView: UIViewRepresentable {
    enum Content: Equatable {
        case readerHTML(html: String, baseDirectory: URL)
        case webArchive(fileURL: URL, originalURL: URL)
    }

    let content: Content
    var onLinkTapped: ((URL) -> Void)?
    var onImageTapped: ((ExpandedImageItem) -> Void)?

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

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(WeakMessageHandler(delegate: context.coordinator), name: Self.imageTapHandlerName)
        config.userContentController.addUserScript(
            WKUserScript(source: Self.imageTapScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.allowsBackForwardNavigationGestures = false
        webView.navigationDelegate = context.coordinator
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onLinkTapped = onLinkTapped
        context.coordinator.onImageTapped = onImageTapped
        guard context.coordinator.lastContent != content else { return }
        context.coordinator.lastContent = content

        switch content {
        case let .readerHTML(html, baseDirectory):
            context.coordinator.currentBaseDirectory = baseDirectory
            let renderedURL = baseDirectory.appendingPathComponent("reader_rendered.html")
            if (try? Data(html.utf8).write(to: renderedURL, options: .atomic)) != nil {
                webView.loadFileURL(renderedURL, allowingReadAccessTo: baseDirectory)
            } else {
                webView.loadHTMLString(html, baseURL: baseDirectory)
            }
        case let .webArchive(fileURL, originalURL):
            context.coordinator.currentBaseDirectory = nil
            if let data = try? Data(contentsOf: fileURL) {
                webView.load(
                    data,
                    mimeType: "application/x-webarchive",
                    characterEncodingName: "utf-8",
                    baseURL: originalURL
                )
            }
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var lastContent: Content?
        var currentBaseDirectory: URL?
        var onLinkTapped: ((URL) -> Void)?
        var onImageTapped: ((ExpandedImageItem) -> Void)?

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
            let item = ExpandedImageItem(
                fileURL: fileURL,
                altText: dict["alt"],
                caption: dict["caption"]
            )
            onImageTapped?(item)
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
