import SwiftUI
import UIKit

public struct ExpandedImageItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let fileURL: URL
    public let altText: String?
    public let caption: String?

    public init(fileURL: URL, altText: String? = nil, caption: String? = nil) {
        self.id = fileURL.path
        self.fileURL = fileURL
        self.altText = altText?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.caption = caption?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var displayDescription: String? {
        if let caption, !caption.isEmpty { return caption }
        if let altText, !altText.isEmpty { return altText }
        return nil
    }
}

/// Full-screen, 120Hz native pinch-to-zoom & pan lightbox for inspecting full-resolution
/// article photos and diagrams, with caption/alt-text overlay and Share/Save to Photos.
struct ImageLightboxView: View {
    let item: ExpandedImageItem

    @Environment(\.dismiss) private var dismiss
    @State private var showChrome = true
    @State private var loadedImage: UIImage?
    @State private var dragOffsetY: CGFloat = 0
    @State private var isZoomed = false

    private var dimensionsLabel: String? {
        guard let image = loadedImage else { return nil }
        let width = Int(image.size.width * image.scale)
        let height = Int(image.size.height * image.scale)
        return "\(width) × \(height)"
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(max(0.35, 1.0 - abs(dragOffsetY) / 360.0))
                .ignoresSafeArea()

            if let loadedImage {
                ZoomableImageScrollView(
                    image: loadedImage,
                    onSingleTap: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showChrome.toggle()
                        }
                    },
                    onZoomChanged: { zoomed in
                        isZoomed = zoomed
                        if zoomed && dragOffsetY != 0 { dragOffsetY = 0 }
                    }
                )
                .ignoresSafeArea()
                .offset(y: dragOffsetY)
                .gesture(
                    DragGesture(minimumDistance: 24)
                        .onChanged { value in
                            guard !isZoomed else { return }
                            if value.translation.height > 0 {
                                dragOffsetY = value.translation.height
                            }
                        }
                        .onEnded { value in
                            guard !isZoomed else {
                                dragOffsetY = 0
                                return
                            }
                            if value.translation.height > 120 {
                                dismiss()
                            } else {
                                withAnimation(.snappy) { dragOffsetY = 0 }
                            }
                        }
                )
            } else {
                ProgressView()
                    .tint(.white)
            }

            if showChrome {
                VStack {
                    topBar
                    Spacer()
                    if let description = item.displayDescription {
                        bottomCaption(description)
                    }
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(!showChrome)
        .task(id: item.fileURL) {
            if let data = try? Data(contentsOf: item.fileURL) {
                loadedImage = UIImage(data: data)
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("Close image")

            Spacer()

            if let dimensionsLabel {
                Text(dimensionsLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
            }

            if loadedImage != nil {
                ShareLink(item: item.fileURL) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("Share or save image")
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
    }

    private func bottomCaption(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.white)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
    }
}

private struct ZoomableImageScrollView: UIViewRepresentable {
    let image: UIImage
    let onSingleTap: () -> Void
    let onZoomChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onSingleTap: onSingleTap, onZoomChanged: onZoomChanged)
    }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.bouncesZoom = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.backgroundColor = .clear

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(imageView)

        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor)
        ])

        context.coordinator.imageView = imageView
        context.coordinator.scrollView = scrollView

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap))
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        return scrollView
    }

    func updateUIView(_ uiView: UIScrollView, context: Context) {
        context.coordinator.onSingleTap = onSingleTap
        context.coordinator.onZoomChanged = onZoomChanged
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            uiView.setZoomScale(1.0, animated: false)
            onZoomChanged(false)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        weak var scrollView: UIScrollView?
        var onSingleTap: () -> Void
        var onZoomChanged: (Bool) -> Void

        init(onSingleTap: @escaping () -> Void, onZoomChanged: @escaping (Bool) -> Void) {
            self.onSingleTap = onSingleTap
            self.onZoomChanged = onZoomChanged
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            onZoomChanged(scrollView.zoomScale > 1.02)
        }

        @objc func handleSingleTap() {
            onSingleTap()
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView, let imageView else { return }
            if scrollView.zoomScale > 1.1 {
                scrollView.setZoomScale(1.0, animated: true)
            } else {
                let point = recognizer.location(in: imageView)
                let zoomScale: CGFloat = 2.6
                let width = scrollView.bounds.width / zoomScale
                let height = scrollView.bounds.height / zoomScale
                let rect = CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height)
                scrollView.zoom(to: rect, animated: true)
            }
        }
    }
}
