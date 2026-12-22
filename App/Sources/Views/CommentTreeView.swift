import HNCore
import SwiftUI

/// Collapsible Hacker News discussion view with:
/// - Persisted collapsed state in SQLite & hidden reply counts
/// - "Collapse Thread from Any Reply"
/// - Quoted-text styling & relative timestamps
/// - Real next-root-comment index navigation
/// - Custom VoiceOver "Top-Level Comments" rotor & explicit reply-depth/age labels
struct CommentTreeView: View {
    let story: Story
    let comments: [Comment]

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
                if !comments.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("Filter comments", text: $threadFilter)
                            .textFieldStyle(.plain)
                            .font(.callout)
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
                    .background(Color.secondary.opacity(0.1))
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
                .overlay {
                    if comments.isEmpty {
                        ContentUnavailableView(
                            "No Comments Cached Yet",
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
                            Image(systemName: "chevron.down.circle.fill")
                                .font(.title)
                                .padding()
                        }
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

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if comment.depth > 0 {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Self.depthColors[comment.depth % Self.depthColors.count])
                    .frame(width: 3)
                    .padding(.leading, CGFloat(min(comment.depth, 6) * 12))
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(comment.author)
                        .font(.caption.bold())
                        .foregroundStyle(isOP ? .orange : (comment.isDeleted ? .secondary : .primary))
                    if isOP {
                        Text("OP")
                            .font(.caption2.bold())
                            .padding(.horizontal, 4)
                            .background(.orange.opacity(0.2), in: Capsule())
                    }
                    Text(comment.createdAt, format: .relative(presentation: .numeric))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if isCollapsed {
                        Text(hiddenDescendantCount > 0 ? "+\(hiddenDescendantCount) hidden" : "Collapsed")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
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

        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                if paragraph.hasPrefix(">") {
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.orange.opacity(0.65))
                            .frame(width: 3)
                        Text(paragraph.dropFirst().trimmingCharacters(in: .whitespaces))
                            .font(.callout)
                            .italic()
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                } else {
                    Text(paragraph)
                        .font(.callout)
                        .foregroundStyle(comment.isDeleted ? .secondary : .primary)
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
