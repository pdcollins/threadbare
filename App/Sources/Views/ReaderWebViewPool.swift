import UIKit
import WebKit

enum ReaderWebViewSlot: Hashable, Sendable, CaseIterable {
    case reader
    case webArchive
    case liveWeb
}

struct ReaderWebViewPoolKey: Hashable, Sendable {
    let storyID: Int
    let slot: ReaderWebViewSlot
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

    func invalidate(for storyID: Int, includeLiveWeb: Bool = false) {
        let slots: [ReaderWebViewSlot] = includeLiveWeb ? ReaderWebViewSlot.allCases : [.reader, .webArchive]
        for slot in slots {
            let key = ReaderWebViewPoolKey(storyID: storyID, slot: slot)
            if let removed = entries.removeValue(forKey: key) {
                removed.webView.stopLoading()
                removed.webView.removeFromSuperview()
            }
            accessOrder.removeAll { $0 == key }
        }
    }

    func invalidateAll() {
        for removed in entries.values {
            removed.webView.stopLoading()
            removed.webView.removeFromSuperview()
        }
        entries.removeAll()
        accessOrder.removeAll()
        activeVisibleRenderKey = nil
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
