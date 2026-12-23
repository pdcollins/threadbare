import HNCore
import SwiftUI

/// Collapsible Hacker News discussion view with:
/// - Persisted collapsed state in SQLite & hidden reply counts
/// - "Collapse Thread from Any Reply"
/// - Quoted-text styling, tappable links, & compact timestamps
/// - Translucent Liquid Glass next-root-comment button with bottom scroll margin
/// - Custom VoiceOver "Top-Level Comments" rotor & explicit reply-depth/age labels
struct CommentTreeView: View {
    let story: Story
    let comments: [Comment]
    var canSwapSide: Bool = false
    var commentsSide: CommentsPaneSide = .trailing
    var onSwapSide: (() -> Void)?
    var onClose: (() -> Void)?
    var headerDragGesture: AnyGesture<Void>?

    @Environment(AppContainer.self) private var container
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var collapsedIDs: Set<Int> = []
    @State private var currentRootIndex = 0
    @State private var threadFilter = ""

    private var topLevelComments: [Comment] {
        comments.filter { $0.depth == 0 }
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if onClose != nil || canSwapSide {
                    HStack(spacing: 10) {
                        Label("\(comments.count) Comments", systemImage: "bubble.left.and.bubble.right")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        if canSwapSide, let onSwapSide {
                            Button(action: onSwapSide) {
                                Label(
                                    commentsSide == .leading ? "Move to Right" : "Move to Left",
                                    systemImage: commentsSide == .leading ? "sidebar.right" : "sidebar.left"
                                )
                                .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        if let onClose {
                            Button(action: onClose) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(.secondary)
                            }
                            .accessibilityLabel("Close comments")
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 6)
                    .contentShape(Rectangle())
                    .modifier(OptionalGestureModifier(gesture: headerDragGesture))
                }

                if !comments.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        TextField("Filter \(comments.count) comments", text: $threadFilter)
                            .textFieldStyle(.plain)
                            .font(.subheadline)
                        if !threadFilter.isEmpty {
                            Button {
                                threadFilter = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .accessibilityLabel("Clear comment filter")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }

                List {
                    ForEach(visibleComments) { entry in
                        CommentRowView(
                            comment: entry.comment,
                            isOP: entry.comment.author == story.author,
                            isCollapsed: collapsedIDs.contains(entry.comment.id),
                            hiddenDescendantCount: entry.hiddenDescendantCount,
                            onToggleCollapse: { toggleCollapse(entry.comment.id) }
                        )
                        .id(entry.comment.id)
                        .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
                        .swipeActions(edge: .trailing) {
                            Button {
                                collapseRootFor(entry.comment)
                            } label: {
                                Label("Collapse Thread", systemImage: "arrow.up.to.line.compact")
                            }
                            .tint(.orange)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .contentMargins(.bottom, 76, for: .scrollContent)
                .overlay {
                    if comments.isEmpty {
                        ContentUnavailableView(
                            "No Comments Yet",
                            systemImage: "bubble.left.and.bubble.right",
                            description: Text("Comments will appear here once loaded or archived offline.")
                        )
                    }
                }
                .accessibilityRotor("Top-Level Comments") {
                    ForEach(topLevelComments) { root in
                        AccessibilityRotorEntry("Comment by \(root.author)", id: root.id)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !topLevelComments.isEmpty {
                        Button {
                            currentRootIndex = (currentRootIndex + 1) % topLevelComments.count
                            let target = topLevelComments[currentRootIndex]
                            if reduceMotion {
                                proxy.scrollTo(target.id, anchor: .top)
                            } else {
                                withAnimation { proxy.scrollTo(target.id, anchor: .top) }
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 44, height: 44)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                                .shadow(color: .black.opacity(0.22), radius: 8, y: 3)
                        }
                        .padding(.trailing, 16)
                        .padding(.bottom, 16)
                        .accessibilityLabel("Jump to next top-level comment")
                    }
                }
            }
            .task(id: story.id) {
                currentRootIndex = 0
                collapsedIDs = (try? await container.repository.fetchCollapsedCommentIDs(for: story.id)) ?? []
            }
        }
    }

    private var visibleComments: [VisibleCommentEntry] {
        var result: [VisibleCommentEntry] = []
        var hiddenBelowDepth: Int?
        var index = 0

        while index < comments.count {
            let comment = comments[index]
            if let limit = hiddenBelowDepth {
                if comment.depth > limit {
                    index += 1
                    continue
                }
                hiddenBelowDepth = nil
            }

            var hiddenCount = 0
            if collapsedIDs.contains(comment.id) {
                hiddenBelowDepth = comment.depth
                var lookahead = index + 1
                while lookahead < comments.count && comments[lookahead].depth > comment.depth {
                    hiddenCount += 1
                    lookahead += 1
                }
            }

            let matchesFilter = threadFilter.isEmpty
                || comment.textHTML.localizedCaseInsensitiveContains(threadFilter)
                || comment.author.localizedCaseInsensitiveContains(threadFilter)
            if matchesFilter {
                result.append(VisibleCommentEntry(comment: comment, hiddenDescendantCount: hiddenCount))
            }
            index += 1
        }
        return result
    }

    private func toggleCollapse(_ id: Int) {
        if collapsedIDs.contains(id) {
            collapsedIDs.remove(id)
        } else {
            collapsedIDs.insert(id)
        }
        let snapshot = collapsedIDs
        Task { try? await container.repository.saveCollapsedCommentIDs(snapshot, for: story.id) }
    }

    private func collapseRootFor(_ comment: Comment) {
        guard let idx = comments.firstIndex(where: { $0.id == comment.id }) else { return }
        for cursor in stride(from: idx, through: 0, by: -1) where comments[cursor].depth == 0 {
            collapsedIDs.insert(comments[cursor].id)
            let snapshot = collapsedIDs
            Task { try? await container.repository.saveCollapsedCommentIDs(snapshot, for: story.id) }
            return
        }
    }
}

private struct OptionalGestureModifier: ViewModifier {
    let gesture: AnyGesture<Void>?

    func body(content: Content) -> some View {
        if let gesture {
            content.gesture(gesture)
        } else {
            content
        }
    }
}

private struct VisibleCommentEntry: Identifiable {
    let comment: Comment
    let hiddenDescendantCount: Int
    var id: Int { comment.id }
}

private struct CommentRowView: View {
    let comment: Comment
    let isOP: Bool
    let isCollapsed: Bool
    let hiddenDescendantCount: Int
    let onToggleCollapse: () -> Void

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
                    }
                }
                if !isCollapsed {
                    formattedCommentBody
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggleCollapse)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint("Double-tap to \(isCollapsed ? "expand" : "collapse") thread")
    }

    @ViewBuilder
    private var formattedCommentBody: some View {
        let paragraphs = Self.plainCommentText(from: comment.textHTML)
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                if paragraph.hasPrefix(">") {
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.orange.opacity(0.65))
                            .frame(width: 2.5)
                        Text(paragraph.dropFirst().trimmingCharacters(in: .whitespaces))
                            .font(.subheadline)
                            .italic()
                            .foregroundStyle(.secondary)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                } else {
                    Text(paragraph)
                        .font(.subheadline)
                        .lineSpacing(3)
                        .foregroundStyle(comment.isDeleted ? .secondary : .primary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var accessibilitySummary: String {
        let age = comment.createdAt.formatted(.relative(presentation: .named))
        let role = isOP ? ", original poster" : ""
        let body = isCollapsed
            ? "Collapsed, \(hiddenDescendantCount) replies hidden."
            : Self.plainCommentText(from: comment.textHTML)
        return "Reply level \(comment.depth) by \(comment.author)\(role), \(age). \(body)"
    }

    private static func plainCommentText(from html: String) -> String {
        html
            .replacingOccurrences(of: "<p>", with: "\n\n")
            .replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&#x2F;", with: "/")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&lt;", with: "<")
    }
}
