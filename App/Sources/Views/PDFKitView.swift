import PDFKit
import SwiftUI

/// Native offline PDF renderer for academic papers, RFCs, and manuals linked from Hacker News.
struct PDFKitView: UIViewRepresentable {
    let fileURL: URL
    var initialPage: Int?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        loadDocument(into: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        if uiView.document?.documentURL != fileURL || context.coordinator.lastInitialPage != initialPage {
            loadDocument(into: uiView, coordinator: context.coordinator)
        }
    }

    private func loadDocument(into view: PDFView, coordinator: Coordinator) {
        let document = PDFDocument(url: fileURL)
        view.document = document
        coordinator.lastInitialPage = initialPage
        if let initialPage, initialPage >= 1,
           let page = document?.page(at: min(initialPage - 1, max(0, (document?.pageCount ?? 1) - 1))) {
            DispatchQueue.main.async {
                view.go(to: page)
            }
        }
    }

    final class Coordinator {
        var lastInitialPage: Int?
    }
}
