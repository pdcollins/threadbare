import PDFKit
import SwiftUI

/// Native offline PDF renderer for academic papers, RFCs, and manuals linked from Hacker News,
/// with persisted last-read page restoration and Find-in-Page support.
struct PDFKitView: UIViewRepresentable {
    let fileURL: URL
    var initialPage: Int?
    var extraBottomInset: CGFloat = 0
    var findController: ReaderFindController?
    var onPageChanged: ((Int) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        context.coordinator.pdfView = view
        context.coordinator.onPageChanged = onPageChanged
        context.coordinator.observePageChanges(for: view)
        loadDocument(into: view, coordinator: context.coordinator)
        context.coordinator.bindFindController(findController)
        applyBottomInset(to: view)
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        context.coordinator.onPageChanged = onPageChanged
        context.coordinator.bindFindController(findController)
        applyBottomInset(to: uiView)
        if uiView.document?.documentURL != fileURL || context.coordinator.lastInitialPage != initialPage {
            loadDocument(into: uiView, coordinator: context.coordinator)
        }
    }

    private func applyBottomInset(to view: PDFView) {
        if let scrollView = view.subviews.first(where: { $0 is UIScrollView }) as? UIScrollView,
           scrollView.contentInset.bottom != extraBottomInset {
            scrollView.contentInset.bottom = extraBottomInset
            scrollView.verticalScrollIndicatorInsets.bottom = extraBottomInset
        }
    }

    private func loadDocument(into view: PDFView, coordinator: Coordinator) {
        let document = PDFDocument(url: fileURL)
        view.document = document
        coordinator.lastInitialPage = initialPage
        coordinator.matches = []
        coordinator.matchIndex = -1
        if let initialPage, initialPage >= 1,
           let page = document?.page(at: min(initialPage - 1, max(0, (document?.pageCount ?? 1) - 1))) {
            DispatchQueue.main.async {
                view.go(to: page)
            }
        }
    }

    @MainActor
    final class Coordinator {
        weak var pdfView: PDFView?
        var lastInitialPage: Int?
        var onPageChanged: ((Int) -> Void)?
        var matches: [PDFSelection] = []
        var matchIndex: Int = -1
        nonisolated(unsafe) private var pageObserver: NSObjectProtocol?

        deinit {
            if let pageObserver {
                NotificationCenter.default.removeObserver(pageObserver)
            }
        }

        func observePageChanges(for view: PDFView) {
            pageObserver = NotificationCenter.default.addObserver(
                forName: .PDFViewPageChanged,
                object: view,
                queue: .main
            ) { [weak self, weak view] _ in
                MainActor.assumeIsolated {
                    guard let self, let view, let page = view.currentPage,
                          let doc = view.document else { return }
                    let pageIndex = doc.index(for: page)
                    if pageIndex != NSNotFound {
                        self.onPageChanged?(pageIndex + 1)
                    }
                }
            }
        }

        func bindFindController(_ controller: ReaderFindController?) {
            guard let controller else { return }
            controller.onSearch = { [weak self, weak controller] query in
                guard let self, let view = self.pdfView, let doc = view.document else { return }
                let found = doc.findString(query, withOptions: .caseInsensitive)
                self.matches = found
                self.matchIndex = found.isEmpty ? -1 : 0
                if let first = found.first {
                    view.setCurrentSelection(first, animate: true)
                    view.go(to: first)
                } else {
                    view.clearSelection()
                }
                controller?.totalMatches = found.count
                controller?.currentMatchIndex = found.isEmpty ? 0 : 1
            }
            controller.onStep = { [weak self, weak controller] delta in
                guard let self, let view = self.pdfView, !self.matches.isEmpty else { return }
                self.matchIndex = ((self.matchIndex + delta) % self.matches.count + self.matches.count) % self.matches.count
                let selection = self.matches[self.matchIndex]
                view.setCurrentSelection(selection, animate: true)
                view.go(to: selection)
                controller?.currentMatchIndex = self.matchIndex + 1
            }
            controller.onClear = { [weak self] in
                guard let self else { return }
                self.matches = []
                self.matchIndex = -1
                self.pdfView?.clearSelection()
            }
        }
    }
}
