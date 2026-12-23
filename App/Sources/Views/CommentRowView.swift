import HNCore
import SwiftUI

struct CommentRowView: View {
    let comment: Comment
    let isOP: Bool
    let isCollapsed: Bool
    let hiddenDescendantCount: Int
    let onToggleCollapse: () -> Void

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
                    Text(Self.attributedCommentBody(from: comment.textHTML, isDeleted: comment.isDeleted))
                        .font(.subheadline)
                        .lineSpacing(3.5)
                        .foregroundStyle(comment.isDeleted ? .secondary : .primary)
                        .tint(.orange)
                        .textSelection(.enabled)
                        .environment(\.openURL, OpenURLAction { url in
                            openURL(url)
                            return .handled
                        })
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: onToggleCollapse)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint("Double-tap to \(isCollapsed ? "expand" : "collapse") thread")
    }

    private var accessibilitySummary: String {
        let age = comment.createdAt.formatted(.relative(presentation: .named))
        let role = isOP ? ", original poster" : ""
        let body = isCollapsed
            ? "Collapsed, \(hiddenDescendantCount) replies hidden."
            : Self.plainCommentText(from: comment.textHTML)
        return "Reply level \(comment.depth) by \(comment.author)\(role), \(age). \(body)"
    }

    /// Builds ONE single `AttributedString` across all paragraphs so native text selection handles
    /// move smoothly across lines and paragraphs, while `<a href>` links stay tappable & open in browser.
    private static func attributedCommentBody(from html: String, isDeleted: Bool) -> AttributedString {
        let normalized = html
            .replacingOccurrences(of: "(?i)<p>", with: "\n\n", options: .regularExpression)
            .replacingOccurrences(of: "(?i)</p>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)

        var result = AttributedString()
        let rawParagraphs = normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for (index, rawPara) in rawParagraphs.enumerated() {
            if index > 0 {
                result.append(AttributedString("\n\n"))
            }
            var paraAttr = parseInlineHTML(rawPara)
            let plainCheck = String(paraAttr.characters).trimmingCharacters(in: .whitespaces)
            if plainCheck.hasPrefix(">") {
                paraAttr.foregroundColor = .secondary
                paraAttr.inlinePresentationIntent = .emphasized
            } else if isDeleted {
                paraAttr.foregroundColor = .secondary
            }
            result.append(paraAttr)
        }
        return result
    }

    private static func parseInlineHTML(_ fragment: String) -> AttributedString {
        guard let regex = try? NSRegularExpression(
            pattern: "(?is)<a\\s+[^>]*href=[\"']([^\"']+)[\"'][^>]*>(.*?)</a>",
            options: []
        ) else {
            return AttributedString(decodeEntities(stripTags(fragment)))
        }

        var output = AttributedString()
        let nsText = fragment as NSString
        var cursor = 0
        let matches = regex.matches(in: fragment, range: NSRange(location: 0, length: nsText.length))

        for match in matches {
            if match.range.location > cursor {
                let before = nsText.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                output.append(AttributedString(decodeEntities(stripTags(before))))
            }
            let href = decodeEntities(nsText.substring(with: match.range(at: 1)))
            let label = decodeEntities(stripTags(nsText.substring(with: match.range(at: 2))))
            var linkAttr = AttributedString(label.isEmpty ? href : label)
            if let url = URL(string: href) {
                linkAttr.link = url
                linkAttr.foregroundColor = .orange
                linkAttr.underlineStyle = .single
            }
            output.append(linkAttr)
            cursor = match.range.location + match.range.length
        }

        if cursor < nsText.length {
            let tail = nsText.substring(from: cursor)
            output.append(AttributedString(decodeEntities(stripTags(tail))))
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

    private static func plainCommentText(from html: String) -> String {
        let normalized = html
            .replacingOccurrences(of: "<p>", with: "\n\n")
            .replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
        return decodeEntities(stripTags(normalized))
    }
}
