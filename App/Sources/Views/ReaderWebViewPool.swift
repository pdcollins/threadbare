import Foundation
import Observation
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

    func hasEntry(for key: ReaderWebViewPoolKey) -> Bool {
        entries[key] != nil
    }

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
                removed.webView.stopLoading()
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

/// Coordinates in-page search across both `WKWebView` (Reader / Web) and `PDFView`.
@MainActor
@Observable
final class ReaderFindController {
    var query: String = ""
    var currentMatchIndex: Int = 0
    var totalMatches: Int = 0

    @ObservationIgnored var onSearch: ((String) -> Void)?
    @ObservationIgnored var onStep: ((Int) -> Void)?
    @ObservationIgnored var onClear: (() -> Void)?
    @ObservationIgnored var onFetchSelection: (() async -> String)?

    func fetchSelectedText() async -> String {
        guard let onFetchSelection else { return "" }
        return await onFetchSelection()
    }

    func search(_ text: String) {
        query = text
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            currentMatchIndex = 0
            totalMatches = 0
            onClear?()
        } else {
            onSearch?(trimmed)
        }
    }

    func nextMatch() {
        guard totalMatches > 0 else { return }
        onStep?(1)
    }

    func previousMatch() {
        guard totalMatches > 0 else { return }
        onStep?(-1)
    }

    func clear() {
        query = ""
        currentMatchIndex = 0
        totalMatches = 0
        onClear?()
    }

    func bind(to webView: WKWebView) {
        onSearch = { [weak webView, weak self] query in
            guard let webView, let encoded = try? JSONEncoder().encode(query),
                  let literal = String(data: encoded, encoding: .utf8) else { return }
            webView.evaluateJavaScript("window.__tbFind ? window.__tbFind(\(literal)) : {total:0,current:0}") { result, _ in
                Self.applyFindResult(result, to: self)
            }
        }
        onStep = { [weak webView, weak self] delta in
            webView?.evaluateJavaScript("window.__tbFindStep ? window.__tbFindStep(\(delta)) : {total:0,current:0}") { result, _ in
                Self.applyFindResult(result, to: self)
            }
        }
        onClear = { [weak webView] in
            webView?.evaluateJavaScript("window.__tbClearFind && window.__tbClearFind()")
        }
        onFetchSelection = { [weak webView] in
            guard let webView else { return "" }
            let script = "((window.getSelection && window.getSelection().toString().trim()) || window.__tbLastNonEmptySelection || '').trim()"
            let raw = (try? await webView.evaluateJavaScript(script)) as? String ?? ""
            if !raw.isEmpty { return raw }
            if let readerWebView = webView as? ReaderWKWebView {
                return readerWebView.recentCachedSelection()
            }
            return ""
        }
    }

    private static func applyFindResult(_ result: Any?, to controller: ReaderFindController?) {
        let dict = result as? [String: Any]
        let total = (dict?["total"] as? Int) ?? 0
        let current = (dict?["current"] as? Int) ?? 0
        Task { @MainActor in
            controller?.totalMatches = total
            controller?.currentMatchIndex = current
        }
    }
}

/// `WKWebView` subclass that adds a native "Highlight" action to the iOS text-selection edit menu.
final class ReaderWKWebView: WKWebView {
    var onHighlightSelection: ((String) -> Void)?
    private var lastNonEmptySelection: String = ""
    private var lastSelectionDate: Date = .distantPast

    func recordSelection(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastNonEmptySelection = trimmed
        lastSelectionDate = .now
    }

    func recentCachedSelection(maxAgeSeconds: TimeInterval = 15) -> String {
        guard !lastNonEmptySelection.isEmpty,
              Date.now.timeIntervalSince(lastSelectionDate) <= maxAgeSeconds else {
            return ""
        }
        return lastNonEmptySelection
    }

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard onHighlightSelection != nil,
              builder.system == .context || builder.system == .main else { return }
        let highlightAction = UIAction(
            title: "Highlight",
            image: UIImage(systemName: "highlighter")
        ) { [weak self] _ in
            self?.triggerHighlightSelection()
        }
        let menu = UIMenu(title: "", options: .displayInline, children: [highlightAction])
        if builder.menu(for: .standardEdit) != nil {
            builder.insertChild(menu, atStartOfMenu: .standardEdit)
        } else if builder.menu(for: .lookup) != nil {
            builder.insertSibling(menu, beforeMenu: .lookup)
        } else {
            builder.insertChild(menu, atStartOfMenu: .root)
        }
    }

    private func triggerHighlightSelection() {
        let cachedFallback = recentCachedSelection()
        let script = "((window.getSelection && window.getSelection().toString().trim()) || window.__tbLastNonEmptySelection || '').trim()"
        evaluateJavaScript(script) { [weak self] result, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let liveText = (result as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let chosen = !liveText.isEmpty ? liveText : cachedFallback
                guard !chosen.isEmpty else { return }
                self.onHighlightSelection?(chosen)
            }
        }
    }
}
