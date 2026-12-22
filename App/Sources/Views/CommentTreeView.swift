import HNCore
import SwiftUI

/// Collapsible Hacker News discussion view with:
/// - Color-coded depth bars + explicit VoiceOver reply-depth labels
/// - Custom VoiceOver "Top-Level Comments" rotor
/// - Floating "Jump to Next Top-Level Comment" button
struct CommentTreeView: View {
    let story: Story
    let comments: [Comment]
    @State private var collapsedIDs: Set<Int> = []

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(visibleComments) { comment in
                    CommentRowView(
                        comment: comment,
                        isCollapsed: collapsedIDs.contains(comment.id),
                        onToggleCollapse: { toggleCollapse(comment.id) }
                    )
                    .id(comment.id)
                }
            }
            .listStyle(.plain)
            .accessibilityRotor("Top-Level Comments") {
                ForEach(comments.filter { $0.depth == 0 }) { root in
                    AccessibilityRotorEntry("Comment by \(root.author)", id: root.id)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                Button {
                    if let nextRoot = comments.first(where: { $0.depth == 0 }) {
                        withAnimation { proxy.scrollTo(nextRoot.id, anchor: .top) }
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

    private var visibleComments: [Comment] {
        var result: [Comment] = []
        var hiddenBelowDepth: Int?
        for comment in comments {
            if let limit = hiddenBelowDepth {
                if comment.depth > limit { continue }
                hiddenBelowDepth = nil
            }
            result.append(comment)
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
    }
}

private struct CommentRowView: View {
    let comment: Comment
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
                HStack {
                    Text(comment.author)
                        .font(.caption.bold())
                    Spacer()
                    if isCollapsed {
                        Text("Collapsed")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                if !isCollapsed {
                    Text(comment.textHTML)
                        .font(.callout)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggleCollapse)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "Reply level \(comment.depth) by \(comment.author). \(isCollapsed ? "Collapsed." : comment.textHTML)"
        )
        .accessibilityHint("Double-tap to \(isCollapsed ? "expand" : "collapse") thread")
    }
}
