import SwiftUI
import WebKit

/// Renders either:
/// - Offline `.webarchive` files (full-page fidelity), OR
/// - Local Reader Mode HTML with `baseURL` pointed at the story's offline folder so local images load in Airplane Mode.
struct OfflineHTMLWebView: UIViewRepresentable {
    enum Content: Equatable {
        case readerHTML(html: String, baseDirectory: URL)
        case webArchive(fileURL: URL, originalURL: URL)
    }

    let content: Content

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.allowsBackForwardNavigationGestures = false
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        switch content {
        case let .readerHTML(html, baseDirectory):
            webView.loadHTMLString(html, baseURL: baseDirectory)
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
}
