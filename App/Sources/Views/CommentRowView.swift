import HNCore
import SwiftUI
import UIKit

struct CommentRowView: View {
    let comment: Comment
    let isOP: Bool
    let isCollapsed: Bool
    let hiddenDescendantCount: Int
    let onToggleCollapse: () -> Void

    @Environment(AppContainer.self) private var container
    @Environment(\.openURL) private var openURL

    private static let depthColors: [Color] = [.orange, .blue, .green, .purple, .pink, .teal]

    private var compactAge: String {
        let seconds = max(0, Int(Date.now.timeIntervalSince(comment.createdAt)))
        if seconds < 3600 { return "\(max(1, seconds / 60))m" }
        if seconds < 86_400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86_400)d"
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
                        onTapCollapse: onToggleCollapse,
                        onOpenLink: { url in
                            if let hnID = URLSanitizer.extractHackerNewsItemID(from: url) {
                                container.navigateToStory(id: hnID, openComments: false)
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
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint("Double-tap to \(isCollapsed ? "expand" : "collapse") thread")
    }

    private var accessibilitySummary: String {
        let role = isOP ? ", original poster" : ""
        let body = isCollapsed
            ? "Collapsed, \(hiddenDescendantCount) replies hidden."
            : CommentHTMLParser.plainText(from: comment.textHTML)
        return "Reply level \(comment.depth) by \(comment.author)\(role), \(compactAge) ago. \(body)"
    }
}

/// Non-scrolling read-only `UITextView` that delivers:
/// - **0ms instant single-tap collapse** (no SwiftUI `.textSelection` double-tap disambiguation delay!)
/// - **Native long-press text selection** with smooth draggable handles across all lines & paragraphs
/// - **Instant tappable links** opening directly in the user's default browser
private struct SelectableCommentTextView: UIViewRepresentable {
    let html: String
    let isDeleted: Bool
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
        if context.coordinator.lastHTML != html || context.coordinator.lastIsDeleted != isDeleted {
            context.coordinator.lastHTML = html
            context.coordinator.lastIsDeleted = isDeleted
            textView.attributedText = CommentHTMLParser.nsAttributedString(from: html, isDeleted: isDeleted)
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
            if let tappedURL = linkURL(at: location, in: textView) {
                onOpenLink(tappedURL)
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

private enum CommentHTMLParser {
    private static let linkRegex = try? NSRegularExpression(
        pattern: "(?is)<a\\s+[^>]*href=[\"']([^\"']+)[\"'][^>]*>(.*?)</a>"
    )

    static func nsAttributedString(from html: String, isDeleted: Bool) -> NSAttributedString {
        let normalized = html
            .replacingOccurrences(of: "(?i)<p>", with: "\n\n", options: .regularExpression)
            .replacingOccurrences(of: "(?i)</p>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)

        let baseFont = UIFont.preferredFont(forTextStyle: .subheadline)
        let italicFont: UIFont = {
            if let desc = baseFont.fontDescriptor.withSymbolicTraits(.traitItalic) {
                return UIFont(descriptor: desc, size: baseFont.pointSize)
            }
            return baseFont
        }()
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 3.5

        let result = NSMutableAttributedString()
        let rawParagraphs = normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for (index, rawPara) in rawParagraphs.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(string: "\n\n", attributes: [.font: baseFont, .paragraphStyle: paragraphStyle]))
            }
            let plainCheck = decodeEntities(stripTags(rawPara)).trimmingCharacters(in: .whitespaces)
            let isQuote = plainCheck.hasPrefix(">")
            let textColor: UIColor = (isQuote || isDeleted) ? .secondaryLabel : .label
            let font = isQuote ? italicFont : baseFont
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: textColor,
                .paragraphStyle: paragraphStyle
            ]
            result.append(parseInline(rawPara, baseAttributes: attrs))
        }
        return result
    }

    static func plainText(from html: String) -> String {
        let normalized = html
            .replacingOccurrences(of: "<p>", with: "\n\n")
            .replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
        return decodeEntities(stripTags(normalized))
    }

    private static func parseInline(_ fragment: String, baseAttributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        guard let regex = linkRegex else {
            return NSAttributedString(string: decodeEntities(stripTags(fragment)), attributes: baseAttributes)
        }
        let output = NSMutableAttributedString()
        let nsText = fragment as NSString
        var cursor = 0
        for match in regex.matches(in: fragment, range: NSRange(location: 0, length: nsText.length)) {
            if match.range.location > cursor {
                let before = nsText.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                output.append(NSAttributedString(string: decodeEntities(stripTags(before)), attributes: baseAttributes))
            }
            let href = decodeEntities(nsText.substring(with: match.range(at: 1)))
            let label = decodeEntities(stripTags(nsText.substring(with: match.range(at: 2))))
            var linkAttrs = baseAttributes
            if let url = URL(string: href) {
                linkAttrs[.link] = url
                linkAttrs[.foregroundColor] = UIColor.systemOrange
                linkAttrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            output.append(NSAttributedString(string: label.isEmpty ? href : label, attributes: linkAttrs))
            cursor = match.range.location + match.range.length
        }
        if cursor < nsText.length {
            let tail = nsText.substring(from: cursor)
            output.append(NSAttributedString(string: decodeEntities(stripTags(tail)), attributes: baseAttributes))
        }
        return output
    }

    private static func stripTags(_ raw: String) -> String {
        raw.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    }

    private static func decodeEntities(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x2F;", with: "/")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }
}
