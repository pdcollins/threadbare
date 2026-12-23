import SwiftUI
import WebKit

/// Renders either:
/// - Offline `.webarchive` files (full-page fidelity), OR
/// - Local Reader Mode HTML via `loadFileURL(_:allowingReadAccessTo:)` so WebKit's sandboxed
///   WebContent process has explicit read access to local images in Airplane Mode.
/// Deduplicates `updateUIView` loads via `Coordinator` so SwiftUI re-renders and iPhone Duo
/// fold/unfold transitions preserve scroll position without tearing down WebContent.
/// Intercepts external link taps so linked articles can be ripped cleanly in-app.
struct OfflineHTMLWebView: UIViewRepresentable {
    enum Content: Equatable {
        case readerHTML(html: String, baseDirectory: URL)
        case webArchive(fileURL: URL, originalURL: URL)
    }

    let content: Content
    var onLinkTapped: ((URL) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(onLinkTapped: onLinkTapped)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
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
        guard context.coordinator.lastContent != content else { return }
        context.coordinator.lastContent = content

        switch content {
        case let .readerHTML(html, baseDirectory):
            let renderedURL = baseDirectory.appendingPathComponent("reader_rendered.html")
            if (try? Data(html.utf8).write(to: renderedURL, options: .atomic)) != nil {
                webView.loadFileURL(renderedURL, allowingReadAccessTo: baseDirectory)
            } else {
                webView.loadHTMLString(html, baseURL: baseDirectory)
            }
        case let .webArchive(fileURL, originalURL):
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

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastContent: Content?
        var onLinkTapped: ((URL) -> Void)?

        init(onLinkTapped: ((URL) -> Void)?) {
            self.onLinkTapped = onLinkTapped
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
