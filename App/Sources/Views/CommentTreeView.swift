import HNCore
import SwiftUI

/// Collapsible Hacker News discussion view with:
/// - Persisted collapsed state in SQLite
/// - "Collapse Thread from Any Reply"
/// - Real next-root-comment index navigation
/// - Custom VoiceOver "Top-Level Comments" rotor & explicit reply-depth labels
struct CommentTreeView: View {
    let story: Story
    let comments: [Comment]

    @Environment(AppContainer.self) private var container
    @State private var collapsedIDs: Set<Int> = []
    @State private var currentRootIndex = 0
    @State private var threadFilter = ""

    private var topLevelComments: [Comment] {
        comments.filter { $0.depth == 0 }
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(visibleComments) { comment in
                    CommentRowView(
                        comment: comment,
                        isOP: comment.author == story.author,
                        isCollapsed: collapsedIDs.contains(comment.id),
                        onToggleCollapse: { toggleCollapse(comment.id) }
                    )
                    .id(comment.id)
                    .swipeActions(edge: .trailing) {
                        Button {
                            collapseRootFor(comment)
                        } label: {
                            Label("Collapse Thread", systemImage: "arrow.up.to.line.compact")
                        }
                        .tint(.orange)
                    }
                }
            }
            .listStyle(.plain)
            .searchable(text: $threadFilter, prompt: "Filter comments")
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
                        withAnimation { proxy.scrollTo(target.id, anchor: .top) }
                    } label: {
                        Image(systemName: "chevron.down.circle.fill")
                            .font(.title)
                            .padding()
                    }
                    .accessibilityLabel("Jump to next top-level comment")
                }
            }
            .task(id: story.id) {
                collapsedIDs = (try? await container.repository.fetchCollapsedCommentIDs(for: story.id)) ?? []
            }
        }
    }

    private var visibleComments: [Comment] {
        var result: [Comment] = []
        var hiddenBelowDepth: Int?
        for comment in comments {
            if let limit = hiddenBelowDepth {
                if comment.depth > limit { continue }
                hiddenBelowDepth = nil
            }
            if threadFilter.isEmpty || comment.textHTML.localizedCaseInsensitiveContains(threadFilter) || comment.author.localizedCaseInsensitiveContains(threadFilter) {
                result.append(comment)
            }
            if collapsedIDs.contains(comment.id) {
                hiddenBelowDepth = comment.depth
            }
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
        for i in stride(from: idx, through: 0, by: -1) {
            if comments[i].depth == 0 {
                collapsedIDs.insert(comments[i].id)
                let snapshot = collapsedIDs
                Task { try? await container.repository.saveCollapsedCommentIDs(snapshot, for: story.id) }
                return
            }
        }
    }
}

private struct CommentRowView: View {
    let comment: Comment
    let isOP: Bool
    let isCollapsed: Bool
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

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(comment.author)
                        .font(.caption.bold())
                        .foregroundStyle(isOP ? .orange : .primary)
                    if isOP {
                        Text("OP")
                            .font(.caption2.bold())
                            .padding(.horizontal, 4)
                            .background(.orange.opacity(0.2), in: Capsule())
                    }
                    Spacer()
                    if isCollapsed {
                        Text("Collapsed")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                if !isCollapsed {
                    Text(Self.plainCommentText(from: comment.textHTML))
                        .font(.callout)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggleCollapse)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "Reply level \(comment.depth) by \(comment.author)\(isOP ? ", original poster" : ""). \(isCollapsed ? "Collapsed." : Self.plainCommentText(from: comment.textHTML))"
        )
        .accessibilityHint("Double-tap to \(isCollapsed ? "expand" : "collapse") thread")
    }

    private static func plainCommentText(from html: String) -> String {
        html
            .replacingOccurrences(of: "<p>", with: "\n\n")
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&lt;", with: "<")
    }
}
