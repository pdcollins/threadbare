import HNCore
import SwiftUI
import UIKit

struct CommentRowView: View {
    let comment: Comment
    let isOP: Bool
    let isCollapsed: Bool
    let hiddenDescendantCount: Int
    var isHighlightedTarget: Bool = false
    var isContextOnly: Bool = false
    var searchQuery: String = ""
    let onToggleCollapse: () -> Void
    var onOpenExternalURL: ((URL) -> Void)?
    var onSaveAsHighlight: ((String, String) -> Void)?
    var onSharePermalink: ((URL) -> Void)?
    var onListenFromHere: (() -> Void)?

    @Environment(AppContainer.self) private var container
    @Environment(\.openURL) private var openURL

    private static let depthColors: [Color] = [.orange, .blue, .green, .purple, .pink, .teal]

    private var compactAge: String {
        let seconds = max(0, Int(Date.now.timeIntervalSince(comment.createdAt)))
        if seconds < 3600 { return "\(max(1, seconds / 60))m" }
        if seconds < 86_400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86_400)d"
    }

    private var permalinkURL: URL {
        URL(string: "https://news.ycombinator.com/item?id=\(comment.id)")!
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if comment.depth > 0 {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Self.depthColors[comment.depth % Self.depthColors.count].opacity(0.85))
                    .frame(width: 2.5)
                    .padding(.leading, CGFloat(min(comment.depth, 5) * 10))
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(comment.author)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isOP ? .orange : (comment.isDeleted ? .secondary : .primary))
                    if isOP {
                        Text("OP")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.orange.opacity(0.16), in: Capsule())
                    }
                    Text(compactAge)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                    if isCollapsed {
                        Text(hiddenDescendantCount > 0 ? "+\(hiddenDescendantCount)" : "Collapsed")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .transition(.opacity)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: onToggleCollapse)

                if !isCollapsed {
                    SelectableCommentTextView(
                        html: comment.textHTML,
                        isDeleted: comment.isDeleted,
                        searchQuery: searchQuery,
                        onTapCollapse: onToggleCollapse,
                        onOpenLink: { url in
                            let scheme = url.scheme?.lowercased()
                            let isHTTP = scheme == "http" || scheme == "https"
                            if let hnID = URLSanitizer.extractHackerNewsItemID(from: url) {
                                container.navigateToStory(id: hnID, openComments: false)
                            } else if isHTTP,
                                      container.downloadSettings.openLinksInAppReader,
                                      let onOpenExternalURL {
                                onOpenExternalURL(url)
                            } else {
                                openURL(url)
                            }
                        }
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipped()
                    .transition(.opacity)
                }
            }
            .clipped()
        }
        .opacity(isContextOnly ? 0.62 : 1.0)
        .padding(isHighlightedTarget ? 8 : 0)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isHighlightedTarget ? Color.orange.opacity(0.14) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isHighlightedTarget ? Color.orange.opacity(0.45) : Color.clear, lineWidth: 1)
        )
        .contextMenu { commentContextMenu }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint("Double-tap to \(isCollapsed ? "expand" : "collapse") thread")
    }

    @ViewBuilder
    private var commentContextMenu: some View {
        let plain = CommentHTMLParser.plainText(from: comment.textHTML)
        if !comment.isDeleted && !plain.isEmpty {
            Button { UIPasteboard.general.string = plain } label: {
                Label("Copy Comment", systemImage: "doc.on.doc")
            }
            if let onSaveAsHighlight {
                Button { onSaveAsHighlight(plain, "HN comment by \(comment.author)") } label: {
                    Label("Save as Highlight", systemImage: "highlighter")
                }
            }
            if let onListenFromHere {
                Button(action: onListenFromHere) {
                    Label("Listen from Here", systemImage: "headphones")
                }
            }
            Divider()
        }
        if let onSharePermalink {
            Button { onSharePermalink(permalinkURL) } label: {
                Label("Share Comment Link", systemImage: "square.and.arrow.up")
            }
        }
        Button { openURL(permalinkURL) } label: {
            Label("Open Comment on HN", systemImage: "arrow.up.right.square")
        }
    }

    private var accessibilitySummary: String {
        let role = isOP ? ", original poster" : ""
        let body = isCollapsed
            ? "Collapsed, \(hiddenDescendantCount) replies hidden."
            : CommentHTMLParser.plainText(from: comment.textHTML)
        return "Reply level \(comment.depth) by \(comment.author)\(role), \(compactAge) ago. \(body)"
    }
}

private struct SelectableCommentTextView: UIViewRepresentable {
    let html: String
    let isDeleted: Bool
    let searchQuery: String
    let onTapCollapse: () -> Void
    let onOpenLink: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTapCollapse: onTapCollapse, onOpenLink: onOpenLink)
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.adjustsFontForContentSizeCategory = true
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.linkTextAttributes = [
            .foregroundColor: UIColor.systemOrange,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        textView.delegate = context.coordinator

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        textView.addGestureRecognizer(tap)
        context.coordinator.textView = textView
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.onTapCollapse = onTapCollapse
        context.coordinator.onOpenLink = onOpenLink
        if context.coordinator.lastHTML != html
            || context.coordinator.lastIsDeleted != isDeleted
            || context.coordinator.lastSearchQuery != searchQuery {
            context.coordinator.lastHTML = html
            context.coordinator.lastIsDeleted = isDeleted
            context.coordinator.lastSearchQuery = searchQuery
            textView.attributedText = CommentHTMLParser.nsAttributedString(
                from: html,
                isDeleted: isDeleted,
                searchQuery: searchQuery
            )
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? uiView.bounds.width
        guard width > 0 else { return nil }
        let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(fitting.height))
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        weak var textView: UITextView?
        var lastHTML: String?
        var lastIsDeleted: Bool?
        var lastSearchQuery: String?
        var onTapCollapse: () -> Void
        var onOpenLink: (URL) -> Void

        init(onTapCollapse: @escaping () -> Void, onOpenLink: @escaping (URL) -> Void) {
            self.onTapCollapse = onTapCollapse
            self.onOpenLink = onOpenLink
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let textView else { return }
            if textView.selectedRange.length > 0 {
                textView.selectedRange = NSRange(location: 0, length: 0)
                return
            }
            let location = recognizer.location(in: textView)
            if linkURL(at: location, in: textView) != nil {
                // Handled exclusively by `textView(_:primaryActionFor:defaultAction:)` to avoid double firing.
                return
            }
            onTapCollapse()
        }

        func textView(
            _ textView: UITextView,
            primaryActionFor textItem: UITextItem,
            defaultAction: UIAction
        ) -> UIAction? {
            if case let .link(url) = textItem.content {
                return UIAction { [onOpenLink] _ in onOpenLink(url) }
            }
            return defaultAction
        }

        private func linkURL(at point: CGPoint, in textView: UITextView) -> URL? {
            guard let position = textView.closestPosition(to: point) else { return nil }
            let index = textView.offset(from: textView.beginningOfDocument, to: position)
            let length = textView.attributedText.length
            guard length > 0 else { return nil }
            for candidate in [index, max(0, index - 1)] where candidate >= 0 && candidate < length {
                if let url = textView.attributedText.attribute(.link, at: candidate, effectiveRange: nil) as? URL {
                    let range = textView.textRange(from: position, to: position)
                    if let range, textView.firstRect(for: range).insetBy(dx: -10, dy: -8).contains(point) {
                        return url
                    }
                }
            }
            return nil
        }
    }
}
