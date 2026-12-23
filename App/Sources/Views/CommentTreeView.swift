import HNCore
import SwiftUI

enum CommentsPaneSide: String, CaseIterable, Identifiable {
    case leading, trailing
    var id: String { rawValue }
    var label: String { self == .leading ? "Left Side" : "Right Side" }
    var toggled: CommentsPaneSide { self == .leading ? .trailing : .leading }
}

/// Collapsible Hacker News discussion view with:
/// - Persisted collapsed state in SQLite & hidden reply counts
/// - "Collapse Thread from Any Reply"
/// - Quoted-text styling, selectable text, & compact timestamps
/// - Online Refresh button in a spacious header bar
/// - Custom VoiceOver "Top-Level Comments" rotor & explicit reply-depth/age labels
struct CommentTreeView: View {
    let story: Story
    let comments: [Comment]
    var canSwapSide: Bool = false
    var commentsSide: CommentsPaneSide = .trailing
    var isRefreshing: Bool = false
    var onRefresh: (() -> Void)?
    var onListenNow: (() -> Void)?
    var onAddToQueue: (() -> Void)?
    var onSwapSide: (() -> Void)?
    var onClose: (() -> Void)?
    var headerDragGesture: AnyGesture<Void>?

    @Environment(AppContainer.self) private var container
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var collapsedIDs: Set<Int> = []
    @State private var threadFilter = ""

    private var topLevelComments: [Comment] {
        comments.filter { $0.depth == 0 }
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            VStack(spacing: 0) {
                if onClose != nil || canSwapSide || onRefresh != nil {
                    headerBar
                }

                if !comments.isEmpty {
                    filterBar(scrollProxy: scrollProxy)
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
                .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.92), value: collapsedIDs)
                .contentMargins(.bottom, 24, for: .scrollContent)
                .overlay {
                    if comments.isEmpty {
                        if isRefreshing {
                            VStack(spacing: 12) {
                                ProgressView()
                                    .controlSize(.regular)
                                Text("Loading comments...")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            ContentUnavailableView(
                                "No Comments Yet",
                                systemImage: "bubble.left.and.bubble.right",
                                description: Text("Comments will appear here once loaded or archived offline.")
                            )
                        }
                    }
                }
                .accessibilityRotor("Top-Level Comments") {
                    ForEach(topLevelComments) { root in
                        AccessibilityRotorEntry("Comment by \(root.author)", id: root.id)
                    }
                }
            }
        }
        .task(id: story.id) {
            collapsedIDs = (try? await container.repository.fetchCollapsedCommentIDs(for: story.id)) ?? []
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Label("\(comments.count) Comments", systemImage: "bubble.left.and.bubble.right")
                .font(.headline)
                .lineLimit(1)
            Spacer(minLength: 6)
            if canSwapSide, let onSwapSide {
                Button(action: onSwapSide) {
                    Label(
                        commentsSide == .leading ? "Right" : "Left",
                        systemImage: commentsSide == .leading ? "sidebar.right" : "sidebar.left"
                    )
                    .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if let onListenNow, let onAddToQueue {
                Menu {
                    Button(action: onListenNow) {
                        Label("Listen Now", systemImage: "play.circle")
                    }
                    Button(action: onAddToQueue) {
                        Label("Add to Queue", systemImage: "text.badge.plus")
                    }
                } label: {
                    Image(systemName: "headphones")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(comments.isEmpty ? .tertiary : .primary)
                        .frame(width: 40, height: 40)
                        .background(Color(.tertiarySystemFill), in: Circle())
                        .contentShape(Circle())
                }
                .disabled(comments.isEmpty)
                .accessibilityLabel("Listen to comments")
            }
            if let onRefresh {
                Button(action: onRefresh) {
                    Group {
                        if isRefreshing {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 17, weight: .semibold))
                        }
                    }
                    .foregroundStyle(container.isOnline ? .primary : .tertiary)
                    .frame(width: 40, height: 40)
                    .background(Color(.tertiarySystemFill), in: Circle())
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!container.isOnline || isRefreshing)
                .accessibilityLabel(container.isOnline ? "Refresh comments" : "Refresh comments unavailable offline")
            }
            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 26))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                        .frame(width: 40, height: 40)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close comments")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .contentShape(Rectangle())
        .modifier(OptionalGestureModifier(gesture: headerDragGesture))
    }

    private func filterBar(scrollProxy: ScrollViewProxy) -> some View {
        let placeOnLeft = canSwapSide && commentsSide == .leading
        return HStack(spacing: 8) {
            if placeOnLeft {
                scrollToTopButton(scrollProxy: scrollProxy)
            }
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

            if !placeOnLeft {
                scrollToTopButton(scrollProxy: scrollProxy)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }
}

private extension CommentTreeView {
    func scrollToTopButton(scrollProxy: ScrollViewProxy) -> some View {
        Button {
            guard let firstID = visibleComments.first?.id else { return }
            if reduceMotion {
                scrollProxy.scrollTo(firstID, anchor: .top)
            } else {
                withAnimation(.easeInOut(duration: 0.35)) {
                    scrollProxy.scrollTo(firstID, anchor: .top)
                }
            }
        } label: {
            Image(systemName: "arrow.up")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 34, height: 34)
                .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Scroll comments to top")
    }

    var visibleComments: [VisibleCommentEntry] {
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

    func toggleCollapse(_ id: Int) {
        let performToggle = {
            if collapsedIDs.contains(id) { collapsedIDs.remove(id) } else { collapsedIDs.insert(id) }
        }
        if reduceMotion { performToggle() } else { withAnimation(.spring(response: 0.28, dampingFraction: 0.92), performToggle) }
        let snapshot = collapsedIDs
        Task { try? await container.repository.saveCollapsedCommentIDs(snapshot, for: story.id) }
    }

    func collapseRootFor(_ comment: Comment) {
        guard let idx = comments.firstIndex(where: { $0.id == comment.id }) else { return }
        for cursor in stride(from: idx, through: 0, by: -1) where comments[cursor].depth == 0 {
            let rootID = comments[cursor].id
            if reduceMotion {
                collapsedIDs.insert(rootID)
            } else {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.92)) { _ = collapsedIDs.insert(rootID) }
            }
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
            content.simultaneousGesture(gesture)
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
