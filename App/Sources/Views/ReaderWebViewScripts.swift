import Foundation
import Observation
import UIKit
import WebKit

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
            let js = "((window.getSelection && window.getSelection().toString().trim()) || window.__tbLastNonEmptySelection || '').trim()"
            let raw = (try? await webView.evaluateJavaScript(js)) as? String ?? ""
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
        let js = "((window.getSelection && window.getSelection().toString().trim()) || window.__tbLastNonEmptySelection || '').trim()"
        evaluateJavaScript(js) { [weak self] result, _ in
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

enum ReaderWebViewScripts {
    static let imageTapHandlerName = "threadbareImageTap"
    static let scrollProgressHandlerName = "threadbareScrollProgress"
    static let selectionChangeHandlerName = "threadbareSelectionChange"

    static let readerBridgeScript = """
    (function() {
      window.__tbLastNonEmptySelection = '';
      document.addEventListener('selectionchange', function() {
        const sel = window.getSelection ? window.getSelection().toString().trim() : '';
        if (sel.length > 0) {
          window.__tbLastNonEmptySelection = sel;
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.threadbareSelectionChange) {
            window.webkit.messageHandlers.threadbareSelectionChange.postMessage({ text: sel });
          }
        }
      });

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

      window.__tbRestoreScroll = function(progress) {
        if (!progress || progress <= 0.01) { return; }
        requestAnimationFrame(function() {
          const doc = document.documentElement;
          const maxScroll = Math.max(0, (doc.scrollHeight || document.body.scrollHeight) - window.innerHeight);
          if (maxScroll > 0) {
            window.scrollTo({ top: Math.round(maxScroll * Math.min(1, Math.max(0, progress))), behavior: 'instant' });
          }
        });
      };

      window.__tbUpdateThemeCSS = function(cssText) {
        let styleEl = document.getElementById('tb-theme-style');
        if (!styleEl) {
          styleEl = document.createElement('style');
          styleEl.id = 'tb-theme-style';
          document.head.appendChild(styleEl);
        }
        styleEl.textContent = cssText;
      };

      function normalizeText(str) {
        return (str || '').replace(/\\s+/g, ' ').trim().toLowerCase();
      }

      const BLOCK_TAGS = new Set([
        'P', 'DIV', 'LI', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6',
        'BLOCKQUOTE', 'PRE', 'TR', 'TD', 'TH', 'FIGCAPTION', 'SECTION', 'ARTICLE'
      ]);

      function closestBlock(node) {
        let el = node && node.parentElement;
        while (el && el !== document.body) {
          if (BLOCK_TAGS.has(el.tagName)) { return el; }
          el = el.parentElement;
        }
        return document.body;
      }

      window.__tbApplyHighlights = function(quotes) {
        document.querySelectorAll('mark.tb-highlight').forEach(function(mark) {
          const parent = mark.parentNode;
          if (!parent) { return; }
          while (mark.firstChild) { parent.insertBefore(mark.firstChild, mark); }
          parent.removeChild(mark);
          parent.normalize();
        });
        if (!quotes || !quotes.length) { return; }
        const root = document.querySelector('.tb-body') || document.body;
        if (!root) { return; }

        quotes.forEach(function(rawQuote) {
          const needle = normalizeText(rawQuote);
          if (needle.length < 3) { return; }

          const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, null);
          const map = [];
          let norm = '';
          let prevSpace = true;
          let prevBlock = null;
          let node;
          while ((node = walker.nextNode())) {
            const raw = node.nodeValue || '';
            if (!raw) { continue; }
            const block = closestBlock(node);
            if (prevBlock && block !== prevBlock && !prevSpace) {
              norm += ' ';
              map.push({ node: node, offset: 0, synthetic: true });
              prevSpace = true;
            }
            prevBlock = block;
            for (let i = 0; i < raw.length; i++) {
              const ch = raw[i];
              if (/\\s/.test(ch)) {
                if (!prevSpace) {
                  norm += ' ';
                  map.push({ node: node, offset: i, synthetic: false });
                  prevSpace = true;
                }
              } else {
                norm += ch.toLowerCase();
                map.push({ node: node, offset: i, synthetic: false });
                prevSpace = false;
              }
            }
          }

          const idx = norm.indexOf(needle);
          if (idx < 0) { return; }
          const endIdx = idx + needle.length - 1;
          if (endIdx >= map.length) { return; }

          // Group contiguous non-synthetic character offsets per text node
          const nodeRanges = [];
          for (let k = idx; k <= endIdx; k++) {
            const entry = map[k];
            if (entry.synthetic) { continue; }
            const last = nodeRanges.length ? nodeRanges[nodeRanges.length - 1] : null;
            if (last && last.node === entry.node) {
              last.end = entry.offset + 1;
            } else {
              nodeRanges.push({ node: entry.node, start: entry.offset, end: entry.offset + 1 });
            }
          }

          for (let i = nodeRanges.length - 1; i >= 0; i--) {
            const nr = nodeRanges[i];
            try {
              const range = document.createRange();
              range.setStart(nr.node, nr.start);
              range.setEnd(nr.node, Math.min(nr.end, (nr.node.nodeValue || '').length));
              const mark = document.createElement('mark');
              mark.className = 'tb-highlight';
              mark.dataset.tbQuote = needle;
              range.surroundContents(mark);
            } catch (_) {}
          }
        });
      };

      window.__tbScrollToHighlight = function(rawQuote, instant) {
        const needle = normalizeText(rawQuote);
        if (!needle) { return false; }
        const marks = Array.from(document.querySelectorAll('mark.tb-highlight'));
        let target = marks.find(function(m) { return m.dataset.tbQuote === needle; });
        if (!target) {
          const prefix = needle.slice(0, 40);
          target = marks.find(function(m) { return (m.dataset.tbQuote || '').indexOf(prefix) >= 0; });
        }
        if (!target) { return false; }

        function scrollToTarget(useInstant) {
          const rect = target.getBoundingClientRect();
          const targetY = Math.max(0, Math.round(window.scrollY + rect.top - window.innerHeight * 0.32));
          window.scrollTo({ top: targetY, behavior: useInstant ? 'instant' : 'smooth' });
        }

        const group = marks.filter(function(m) { return m.dataset.tbQuote === target.dataset.tbQuote; });
        group.forEach(function(m) { m.classList.add('tb-highlight-focus'); });
        setTimeout(function() {
          group.forEach(function(m) { m.classList.remove('tb-highlight-focus'); });
        }, 1800);

        requestAnimationFrame(function() {
          scrollToTarget(Boolean(instant));
          if (instant) {
            setTimeout(function() { scrollToTarget(true); }, 160);
          }
        });
        return true;
      };
    })();
    """

    static let findInPageScript = """
    (function() {
      let findMatches = [];
      let findIndex = -1;

      window.__tbClearFind = function() {
        document.querySelectorAll('mark.tb-find-match, mark.tb-find-current').forEach(function(mark) {
          const parent = mark.parentNode;
          if (!parent) { return; }
          while (mark.firstChild) { parent.insertBefore(mark.firstChild, mark); }
          parent.removeChild(mark);
          parent.normalize();
        });
        findMatches = [];
        findIndex = -1;
        return { total: 0, current: 0 };
      };

      function focusFindIndex(nextIdx) {
        if (!findMatches.length) { return { total: 0, current: 0 }; }
        if (findIndex >= 0 && findIndex < findMatches.length) {
          findMatches[findIndex].className = 'tb-find-match';
        }
        findIndex = ((nextIdx % findMatches.length) + findMatches.length) % findMatches.length;
        const active = findMatches[findIndex];
        active.className = 'tb-find-current';
        active.scrollIntoView({ behavior: 'smooth', block: 'center' });
        return { total: findMatches.length, current: findIndex + 1 };
      }

      window.__tbFind = function(query) {
        window.__tbClearFind();
        const q = (query || '').trim();
        if (!q) { return { total: 0, current: 0 }; }
        const lower = q.toLowerCase();
        const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
          acceptNode: function(n) {
            if (!n.parentNode) { return NodeFilter.FILTER_REJECT; }
            const tag = n.parentNode.nodeName;
            if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT') { return NodeFilter.FILTER_REJECT; }
            return (n.nodeValue && n.nodeValue.toLowerCase().indexOf(lower) >= 0) ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_REJECT;
          }
        });
        const nodes = [];
        let cur;
        while ((cur = walker.nextNode())) { nodes.push(cur); }
        nodes.forEach(function(textNode) {
          let remaining = textNode;
          while (remaining && findMatches.length < 300) {
            const text = remaining.nodeValue || '';
            const pos = text.toLowerCase().indexOf(lower);
            if (pos < 0) { break; }
            const matchNode = remaining.splitText(pos);
            const afterNode = matchNode.splitText(q.length);
            const mark = document.createElement('mark');
            mark.className = 'tb-find-match';
            matchNode.parentNode.insertBefore(mark, matchNode);
            mark.appendChild(matchNode);
            findMatches.push(mark);
            remaining = afterNode;
          }
        });
        return focusFindIndex(0);
      };

      window.__tbFindStep = function(delta) {
        return focusFindIndex(findIndex + delta);
      };
    })();
    """
}
