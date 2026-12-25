import SwiftUI
import UIKit
import WebKit

extension OfflineHTMLWebView {
    final class Coordinator: NSObject, WKScriptMessageHandler {
        private static let allowedLightboxExtensions: Set<String> = [
            "jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "avif"
        ]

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
        var pendingPreservedScrollProgress: Double?
        var currentBaseDirectory: URL?
        var currentRenderedFileURL: URL?
        var currentWebArchiveURL: URL?
        var currentOriginalURL: URL?
        var currentLiveURL: URL?
        var fallbackHTML: String?
        var didAttemptInlineFallback = false
        var domReloadRetries = 0
        var processTerminateRetries = 0
        var unpooledWebView: WKWebView?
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

        @MainActor
        func teardownUnpooledWebView() {
            guard let webView = unpooledWebView else { return }
            scrollObservation?.invalidate()
            scrollObservation = nil
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.configuration.userContentController.removeAllScriptMessageHandlers()
            webView.removeFromSuperview()
            unpooledWebView = nil
        }

        func observeScrollProgress(on scrollView: UIScrollView) {
            scrollObservation?.invalidate()
            scrollObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] observedView, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.hasCompletedInitialPaint else { return }
                    let topInset = observedView.adjustedContentInset.top
                    let bottomInset = observedView.adjustedContentInset.bottom
                    let scrollable = observedView.contentSize.height + topInset + bottomInset - observedView.bounds.height
                    guard scrollable > 10 else {
                        if self.lastReportedScrollProgress != 0 {
                            self.lastReportedScrollProgress = 0
                            self.onScrollProgressChanged?(0)
                        }
                        return
                    }
                    let raw = (observedView.contentOffset.y + topInset) / scrollable
                    let progress = min(1.0, max(0.0, Double(raw)))
                    if abs(progress - self.lastReportedScrollProgress) >= 0.002 || progress == 0 || progress == 1 {
                        self.lastReportedScrollProgress = progress
                        self.onScrollProgressChanged?(progress)
                    }
                }
            }
        }

        func prepareForNewLoad(_ content: Content, webView: WKWebView? = nil) {
            if hasCompletedInitialPaint,
               let previous = lastContent,
               Self.isSameLogicalDocument(previous, content) {
                let liveFraction = webView.map { Self.currentScrollFraction(of: $0.scrollView) } ?? 0
                let bestFraction = max(liveFraction, lastReportedScrollProgress > 0 ? lastReportedScrollProgress : 0)
                if bestFraction > 0.005 {
                    pendingPreservedScrollProgress = bestFraction
                }
            } else {
                pendingPreservedScrollProgress = nil
            }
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

        private static func isSameLogicalDocument(_ lhs: Content, _ rhs: Content) -> Bool {
            switch (lhs, rhs) {
            case let (.readerHTML(_, _, keyA), .readerHTML(_, _, keyB)):
                return !keyA.isEmpty && keyA == keyB
            case let (.webArchive(_, urlA, _), .webArchive(_, urlB, _)),
                 let (.stagedRawHTML(_, urlA), .webArchive(_, urlB, _)),
                 let (.webArchive(_, urlA, _), .stagedRawHTML(_, urlB)),
                 let (.stagedRawHTML(_, urlA), .stagedRawHTML(_, urlB)),
                 let (.liveURL(urlA), .liveURL(urlB)):
                return urlA == urlB
            default:
                return false
            }
        }

        @MainActor
        static func currentScrollFraction(of scrollView: UIScrollView) -> Double {
            let topInset = scrollView.adjustedContentInset.top
            let bottomInset = scrollView.adjustedContentInset.bottom
            let scrollable = scrollView.contentSize.height + topInset + bottomInset - scrollView.bounds.height
            guard scrollable > 10 else { return 0 }
            return min(1.0, max(0.0, Double((scrollView.contentOffset.y + topInset) / scrollable)))
        }

        @MainActor
        static func restoreNativeScrollFraction(_ fraction: Double, on scrollView: UIScrollView) {
            let apply: @MainActor (UIScrollView) -> Void = { observed in
                let topInset = observed.adjustedContentInset.top
                let bottomInset = observed.adjustedContentInset.bottom
                let scrollable = observed.contentSize.height + topInset + bottomInset - observed.bounds.height
                guard scrollable > 10 else { return }
                let targetY = CGFloat(min(1.0, max(0.0, fraction))) * scrollable - topInset
                observed.setContentOffset(CGPoint(x: observed.contentOffset.x, y: targetY), animated: false)
            }
            apply(scrollView)
            Task { @MainActor [weak scrollView] in
                try? await Task.sleep(for: .milliseconds(120))
                guard let scrollView,
                      !scrollView.isTracking,
                      !scrollView.isDragging,
                      !scrollView.isDecelerating else { return }
                apply(scrollView)
            }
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
            guard message.name == ReaderWebViewScripts.imageTapHandlerName,
                  let dict = message.body as? [String: String],
                  let src = dict["src"], !src.isEmpty,
                  let baseDir = currentBaseDirectory else { return }
            let trimmed = src.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.hasPrefix("/"), !trimmed.contains(".."), !trimmed.contains(":") else { return }
            let resolvedBase = baseDir.resolvingSymlinksInPath().standardized
            let basePrefix = resolvedBase.path.hasSuffix("/") ? resolvedBase.path : resolvedBase.path + "/"
            let fileURL = resolvedBase.appendingPathComponent(trimmed).standardized
            guard fileURL.path.hasPrefix(basePrefix),
                  Self.allowedLightboxExtensions.contains(fileURL.pathExtension.lowercased()),
                  FileManager.default.fileExists(atPath: fileURL.path),
                  fileURL.resolvingSymlinksInPath().standardized.path.hasPrefix(basePrefix) else { return }
            onImageTapped?(ExpandedImageItem(fileURL: fileURL, altText: dict["alt"], caption: dict["caption"]))
        }
    }
}

extension OfflineHTMLWebView.Coordinator: WKNavigationDelegate {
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
        let preserved = pendingPreservedScrollProgress
        pendingPreservedScrollProgress = nil
        let targetScroll = preserved ?? (initialScrollProgress > 0.01 ? initialScrollProgress : nil)
        if let target = pendingHighlightScrollQuote, !target.isEmpty {
            didRestoreInitialScroll = true
            scrollToPendingHighlightIfReady(in: webView, isFreshLoad: true, fallbackRestoreScroll: true)
        } else {
            syncHighlightsIfNeeded(pendingHighlightQuotes, in: webView)
            if !didRestoreInitialScroll, let targetScroll, targetScroll > 0.005 {
                didRestoreInitialScroll = true
                if case .readerHTML = lastContent {
                    webView.evaluateJavaScript("window.__tbRestoreScroll && window.__tbRestoreScroll(\(targetScroll))")
                } else {
                    Self.restoreNativeScrollFraction(targetScroll, on: webView.scrollView)
                }
            }
        }
        onFirstPaint?()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { recoverOrReveal(webView: webView, error: error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { recoverOrReveal(webView: webView, error: error) }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let liveFraction = Self.currentScrollFraction(of: webView.scrollView)
        let bestFraction = max(liveFraction, lastReportedScrollProgress > 0 ? lastReportedScrollProgress : 0)
        if bestFraction > 0.005 { pendingPreservedScrollProgress = bestFraction }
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
        guard navigationAction.navigationType == .linkActivated else {
            return .allow
        }
        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased() else {
            return .cancel
        }
        if scheme == "http" || scheme == "https" {
            onLinkTapped?(url)
            return .cancel
        }
        if scheme == "mailto" || scheme == "tel" {
            onLinkTapped?(url)
            return .cancel
        }
        // Allow same-document `#anchor` jumps inside local Reader HTML, block all other schemes (`javascript:`, `data:`, external `file://`).
        if scheme == "file",
           let currentRenderedFileURL,
           url.resolvingSymlinksInPath().standardized.path == currentRenderedFileURL.resolvingSymlinksInPath().standardized.path,
           url.fragment != nil {
            return .allow
        }
        return .cancel
    }
}
