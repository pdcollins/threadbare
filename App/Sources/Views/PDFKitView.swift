import PDFKit
import SwiftUI

/// Native offline PDF renderer for academic papers, RFCs, and manuals linked from Hacker News.
struct PDFKitView: UIViewRepresentable {
    let fileURL: URL

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.document = PDFDocument(url: fileURL)
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        if uiView.document?.documentURL != fileURL {
            uiView.document = PDFDocument(url: fileURL)
        }
    }
}
