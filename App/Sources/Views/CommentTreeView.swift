import AudioReader
import HNCore
import SwiftUI

enum CommentsPaneSide: String, CaseIterable, Identifiable {
    case leading, trailing
    var id: String { rawValue }
    var label: String { self == .leading ? "Left Side" : "Right Side" }
    var toggled: CommentsPaneSide { self == .leading ? .trailing : .leading }
}

/// Collapsible Hacker News discussion view with persisted collapsed state, decoded-text search
/// preserving parent context, next-thread jump navigation, collapse/expand all, and comment actions.
struct CommentTreeView: View {
    let story: Story
    let comments: [Comment]
    var canSwapSide: Bool = false
    var commentsSide: CommentsPaneSide = .trailing
    var isRefreshing: Bool = false
    var highlightedCommentID: Int?
    var onRefresh: (() -> Void)?
    var onListenNow: (() -> Void)?
    var onAddToQueue: (() -> Void)?
    var onListenFromComment: ((Int) -> Void)?
    var onSaveCommentHighlight: ((String, String) -> Void)?
    var onShareCommentPermalink: ((URL) -> Void)?
    var onOpenExternalURL: ((URL) -> Void)?
    var onSwapSide: (() -> Void)?
    var onClose: (() -> Void)?
    var headerDragGesture: AnyGesture<Void>?

    @Environment(AppContainer.self) private var container
    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var collapsedIDs: Set<Int> = []
    @State private var threadFilter = ""
    @FocusState private var isFilterFocused: Bool
    @State private var visibleRowIDs: Set<Int> = []
    @State private var topInViewRowIDs: Set<Int> = []
    @State private var listTopGlobalY: CGFloat = 0
    @State private var collapseScrollTask: Task<Void, Never>?

    private var topLevelComments: [Comment] { comments.filter { $0.depth == 0 } }

    private var allTopLevelCollapsed: Bool {
        !topLevelComments.isEmpty && topLevelComments.allSatisfy { collapsedIDs.contains($0.id) }
    }

    private var highlightScrollKey: String {
        "\(story.id)-\(highlightedCommentID ?? 0)-\(comments.count)"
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
                    let currentListTopY = listTopGlobalY
                    let isFiltering = !threadFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ForEach(visibleComments) { entry in
                        CommentRowView(
                            comment: entry.comment,
                            isOP: entry.comment.author == story.author,
                            isCollapsed: !isFiltering && collapsedIDs.contains(entry.comment.id),
                            hiddenDescendantCount: entry.hiddenDescendantCount,
                            isHighlightedTarget: highlightedCommentID == entry.comment.id,
                            isContextOnly: entry.isContextOnly,
                            searchQuery: threadFilter,
                            onToggleCollapse: { toggleCollapse(entry.comment.id, using: scrollProxy) },
                            onOpenExternalURL: onOpenExternalURL,
                            onSaveAsHighlight: onSaveCommentHighlight,
                            onSharePermalink: onShareCommentPermalink,
                            onListenFromHere: onListenFromComment.map { handler in { handler(entry.comment.id) } }
                        )
                        .id(entry.comment.id)
                        .onAppear { visibleRowIDs.insert(entry.comment.id) }
                        .onDisappear { visibleRowIDs.remove(entry.comment.id); topInViewRowIDs.remove(entry.comment.id) }
                        .onGeometryChange(for: Bool.self) { [currentListTopY] proxy in
                            proxy.frame(in: .global).minY >= currentListTopY - 8
                        } action: { isTopInView in
                            if isTopInView { topInViewRowIDs.insert(entry.comment.id) } else { topInViewRowIDs.remove(entry.comment.id) }
                        }
                        .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
                    }
                }
                .listStyle(.plain)
                .id(story.id)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { listTopGlobalY = $0 }
                .scrollContentBackground(.hidden)
                .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.92), value: collapsedIDs)
                .contentMargins(.bottom, audioReader.isPlayerVisible ? 184 : 64, for: .scrollContent)
                .overlay(alignment: .bottomTrailing) {
                    if topLevelComments.count > 1 && threadFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        nextThreadButton(scrollProxy: scrollProxy)
                            .padding(.trailing, 14)
                            .padding(.bottom, audioReader.isPlayerVisible ? 190 : 16)
                    }
                }
                .overlay { emptyOverlay }
                .accessibilityRotor("Top-Level Comments") {
                    ForEach(topLevelComments) { root in
                        AccessibilityRotorEntry("Comment by \(root.author)", id: root.id)
                    }
                }
            }
            .task(id: highlightScrollKey) {
                await scrollToHighlightedIfNeeded(using: scrollProxy)
            }
        }
        .onChange(of: story.id) { _, _ in
            threadFilter = ""
            isFilterFocused = false
            visibleRowIDs.removeAll()
            topInViewRowIDs.removeAll()
            collapsedIDs.removeAll()
        }
        .task(id: story.id) {
            collapsedIDs = (try? await container.repository.fetchCollapsedCommentIDs(for: story.id)) ?? []
        }
    }

    @ViewBuilder
    private var emptyOverlay: some View {
        if comments.isEmpty {
            if isRefreshing {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.regular)
                    Text("Loading comments...").font(.subheadline).foregroundStyle(.secondary)
                }
            } else {
                ContentUnavailableView(
                    "No Comments Yet",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("Comments will appear here once loaded or archived offline.")
                )
            }
        } else if visibleComments.isEmpty && !threadFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentUnavailableView.search(text: threadFilter)
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Label("\(comments.count) Comments", systemImage: "bubble.left.and.bubble.right")
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 4)
            if canSwapSide, let onSwapSide {
                Button(action: onSwapSide) {
                    Image(systemName: commentsSide == .leading ? "sidebar.right" : "sidebar.left")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary)
                        .frame(width: 36, height: 36).background(Color(.tertiarySystemFill), in: Circle()).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(commentsSide == .leading ? "Move comments to right side" : "Move comments to left side")
                .accessibilityIdentifier("qa.comments.swapSide").help(commentsSide == .leading ? "Move comments to right side" : "Move comments to left side")
            }
            if !topLevelComments.isEmpty {
                Button { toggleCollapseAllTopLevel() } label: {
                    Image(systemName: allTopLevelCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary)
                        .frame(width: 36, height: 36).background(Color(.tertiarySystemFill), in: Circle()).contentShape(Circle())
                }
                .buttonStyle(.plain).accessibilityLabel(allTopLevelCollapsed ? "Expand all threads" : "Collapse all threads")
                .accessibilityIdentifier("qa.comments.collapseAll")
            }
            if let onListenNow, let onAddToQueue {
                Menu {
                    Button(action: onListenNow) { Label("Listen Now", systemImage: "play.circle") }
                    Button(action: onAddToQueue) { Label("Add to Queue", systemImage: "text.badge.plus") }
                } label: {
                    Image(systemName: "headphones")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(comments.isEmpty ? .tertiary : .primary)
                        .frame(width: 36, height: 36).background(Color(.tertiarySystemFill), in: Circle()).contentShape(Circle())
                }
                .disabled(comments.isEmpty).accessibilityLabel("Listen to comments").accessibilityIdentifier("qa.comments.listen")
            }
            if let onRefresh {
                Button(action: onRefresh) {
                    Group {
                        if isRefreshing { ProgressView().controlSize(.small) } else {
                            Image(systemName: "arrow.clockwise").font(.system(size: 16, weight: .semibold))
                        }
                    }
                    .foregroundStyle(container.isOnline ? .primary : .tertiary)
                    .frame(width: 36, height: 36).background(Color(.tertiarySystemFill), in: Circle()).contentShape(Circle())
                }
                .buttonStyle(.plain).disabled(!container.isOnline || isRefreshing)
                .accessibilityLabel(container.isOnline ? "Refresh comments" : "Refresh comments unavailable offline").accessibilityIdentifier("qa.comments.refresh")
            }
            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 25)).symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
                        .frame(width: 36, height: 36).contentShape(Circle())
                }.buttonStyle(.plain).accessibilityLabel("Close comments").accessibilityIdentifier("qa.comments.close")
            }
        }
        .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 10)
        .contentShape(Rectangle()).modifier(OptionalGestureModifier(gesture: headerDragGesture))
    }

    private func filterBar(scrollProxy: ScrollViewProxy) -> some View {
        let placeOnLeft = canSwapSide && commentsSide == .leading
        return HStack(spacing: 8) {
            if placeOnLeft { scrollToTopButton(scrollProxy: scrollProxy) }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.subheadline).foregroundStyle(.secondary)
                TextField("Filter \(comments.count) comments", text: $threadFilter)
                    .textFieldStyle(.plain).font(.subheadline).focused($isFilterFocused).accessibilityIdentifier("qa.comments.filterField")
                if !threadFilter.isEmpty {
                    Button { threadFilter = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Clear comment filter")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 10))
            if !placeOnLeft { scrollToTopButton(scrollProxy: scrollProxy) }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }
}

private extension CommentTreeView {
    func scrollToTopButton(scrollProxy: ScrollViewProxy) -> some View {
        Button {
            guard let firstID = visibleComments.first?.id else { return }
            scrollTo(id: firstID, using: scrollProxy)
        } label: {
            Image(systemName: "arrow.up").font(.system(size: 14, weight: .semibold)).foregroundStyle(.primary)
                .frame(width: 34, height: 34).background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("Scroll comments to top").accessibilityIdentifier("qa.comments.scrollTop")
    }

    func nextThreadButton(scrollProxy: ScrollViewProxy) -> some View {
        Button { jumpToNextTopLevelThread(using: scrollProxy) } label: {
            Image(systemName: "chevron.down").font(.system(size: 16, weight: .bold)).foregroundStyle(.primary)
                .frame(width: 40, height: 40).background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.20), radius: 8, y: 3)
        }.buttonStyle(.plain).accessibilityLabel("Next top-level comment").accessibilityIdentifier("qa.comments.nextThread")
    }

    func jumpToNextTopLevelThread(using scrollProxy: ScrollViewProxy) {
        let entries = visibleComments
        guard !entries.isEmpty else { return }
        let topVisibleIdx = entries.firstIndex(where: { visibleRowIDs.contains($0.id) }) ?? 0
        if let nextRoot = entries[(topVisibleIdx + 1)...].first(where: { $0.comment.depth == 0 }) {
            scrollTo(id: nextRoot.id, using: scrollProxy)
        } else if let firstRoot = entries.first(where: { $0.comment.depth == 0 }) {
            scrollTo(id: firstRoot.id, using: scrollProxy)
        }
    }

    func scrollTo(id: Int, using scrollProxy: ScrollViewProxy) {
        if reduceMotion {
            scrollProxy.scrollTo(id, anchor: .top)
        } else {
            withAnimation(.easeInOut(duration: 0.30)) { scrollProxy.scrollTo(id, anchor: .top) }
        }
    }

    func scrollToHighlightedIfNeeded(using scrollProxy: ScrollViewProxy) async {
        guard let target = highlightedCommentID,
              let targetIndex = comments.firstIndex(where: { $0.id == target }) else { return }
        // Expand any collapsed ancestors of the target comment so it's guaranteed visible.
        var ancestorDepth = comments[targetIndex].depth
        var toExpand: Set<Int> = []
        for idx in stride(from: targetIndex - 1, through: 0, by: -1) where comments[idx].depth < ancestorDepth {
            toExpand.insert(comments[idx].id)
            ancestorDepth = comments[idx].depth
            if ancestorDepth == 0 { break }
        }
        if !toExpand.isDisjoint(with: collapsedIDs) {
            collapsedIDs.subtract(toExpand)
        }
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled else { return }
        scrollTo(id: target, using: scrollProxy)
    }

    var visibleComments: [VisibleCommentEntry] {
        let trimmedQuery = threadFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty {
            return filteredCommentsWithContext(query: trimmedQuery)
        }

        var result: [VisibleCommentEntry] = []
        var hiddenBelowDepth: Int?
        var index = 0
        while index < comments.count {
            let comment = comments[index]
            if let limit = hiddenBelowDepth {
                if comment.depth > limit { index += 1; continue }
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
            result.append(VisibleCommentEntry(comment: comment, hiddenDescendantCount: hiddenCount, isContextOnly: false))
            index += 1
        }
        return result
    }

    func filteredCommentsWithContext(query: String) -> [VisibleCommentEntry] {
        var matchedIndices = Set<Int>()
        for (idx, comment) in comments.enumerated() {
            let plain = CommentHTMLParser.plainText(from: comment.textHTML)
            if plain.localizedCaseInsensitiveContains(query) || comment.author.localizedCaseInsensitiveContains(query) {
                matchedIndices.insert(idx)
            }
        }
        guard !matchedIndices.isEmpty else { return [] }

        var includedIndices = matchedIndices
        for idx in matchedIndices {
            var neededDepth = comments[idx].depth
            for back in stride(from: idx - 1, through: 0, by: -1) where comments[back].depth < neededDepth {
                includedIndices.insert(back)
                neededDepth = comments[back].depth
                if neededDepth == 0 { break }
            }
        }
        return includedIndices.sorted().map { idx in
            VisibleCommentEntry(
                comment: comments[idx],
                hiddenDescendantCount: 0,
                isContextOnly: !matchedIndices.contains(idx)
            )
        }
    }

    func toggleCollapse(_ id: Int, using scrollProxy: ScrollViewProxy) {
        let isCollapsing = !collapsedIDs.contains(id)
        let topWasClippedOffscreen = isCollapsing && !topInViewRowIDs.contains(id)
        let performToggle = {
            if isCollapsing { collapsedIDs.insert(id) } else { collapsedIDs.remove(id) }
        }
        if reduceMotion { performToggle() } else { withAnimation(.spring(response: 0.28, dampingFraction: 0.92), performToggle) }
        if isCollapsing {
            collapseScrollTask?.cancel()
            collapseScrollTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled, collapsedIDs.contains(id) else { return }
                if topWasClippedOffscreen || !topInViewRowIDs.contains(id) { scrollTo(id: id, using: scrollProxy) }
            }
        } else { collapseScrollTask?.cancel() }
        persistCollapsedState()
    }

    func toggleCollapseAllTopLevel() {
        let performToggle = {
            if allTopLevelCollapsed { collapsedIDs.removeAll() } else { collapsedIDs = Set(topLevelComments.map(\.id)) }
        }
        if reduceMotion { performToggle() } else { withAnimation(.spring(response: 0.28, dampingFraction: 0.92), performToggle) }
        persistCollapsedState()
    }

    func persistCollapsedState() {
        let snapshot = collapsedIDs
        Task { try? await container.repository.saveCollapsedCommentIDs(snapshot, for: story.id) }
    }
}

private struct OptionalGestureModifier: ViewModifier {
    let gesture: AnyGesture<Void>?
    func body(content: Content) -> some View {
        if let gesture { content.simultaneousGesture(gesture) } else { content }
    }
}

private struct VisibleCommentEntry: Identifiable {
    let comment: Comment
    let hiddenDescendantCount: Int
    let isContextOnly: Bool
    var id: Int { comment.id }
}
