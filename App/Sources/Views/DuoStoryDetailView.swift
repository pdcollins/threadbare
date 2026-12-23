import HNCore
import SwiftUI

enum CommentsPaneSide: String, CaseIterable, Identifiable {
    case leading
    case trailing

    var id: String { rawValue }

    var label: String {
        switch self {
        case .leading: "Left Side"
        case .trailing: "Right Side"
        }
    }

    var toggled: CommentsPaneSide {
        self == .leading ? .trailing : .leading
    }
}

/// Article-first detail view with silky-smooth 120Hz floating slide-out Comments across all orientations:
/// - `ArticleReaderView` stays mounted at fixed full width so `WKWebView` NEVER resizes, reflows, or jumps scroll.
/// - Landscape wide screens (iPhone Duo unfolded landscape / iPad): a single fixed-width floating drawer slides
///   smoothly in/out from Left or Right via GPU `.offset(x:)` (zero squished list cells, zero double-drawer glitch,
///   tap outside scrim or swipe header to dismiss, and clear of iPhone Duo's right-edge floating toolbar rail).
/// - Portrait screens (folded 5.4" and unfolded 7.6" portrait): native floating bottom sheet with detents.
/// - Comments are always cached locally alongside the article in SQLite.
struct DuoStoryDetailView: View {
    let story: Story

    @Environment(AppContainer.self) private var container
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage("commentsPaneSide") private var commentsSideRaw: String = CommentsPaneSide.trailing.rawValue
    @State private var isShowingComments = false
    @State private var containerSize: CGSize = .zero
    @State private var isSwappingSide = false
    @State private var portraitSheetDetent: PresentationDetent = .fraction(0.68)
    @GestureState private var headerDragOffset: CGFloat = 0
    @State private var comments: [Comment] = []
    @State private var readerMode: ReaderDisplayMode = .reader
    @State private var hasWebArchive = false

    private var isLandscapeWide: Bool {
        containerSize.width > containerSize.height && containerSize.width >= 640
    }

    private var commentsSide: CommentsPaneSide {
        get { CommentsPaneSide(rawValue: commentsSideRaw) ?? .trailing }
        nonmutating set { commentsSideRaw = newValue.rawValue }
    }

    private var displayedCommentCount: Int {
        max(comments.count, story.commentCount)
    }

    private var portraitSheetBinding: Binding<Bool> {
        Binding(
            get: { isShowingComments && !isLandscapeWide },
            set: { newValue in
                if !newValue && !isLandscapeWide {
                    isShowingComments = false
                }
            }
        )
    }

    private var drawerSpring: Animation {
        .spring(response: 0.32, dampingFraction: 0.88, blendDuration: 0.08)
    }

    var body: some View {
        let drawerWidth = min(430, max(320, containerSize.width * 0.45))

        ZStack(alignment: commentsSide == .leading ? .leading : .trailing) {
            ArticleReaderView(
                story: story,
                comments: comments,
                viewMode: $readerMode,
                hasWebArchive: $hasWebArchive
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if isLandscapeWide {
                // Tap-outside dimming scrim
                Color.black
                    .opacity(isShowingComments ? 0.30 : 0)
                    .ignoresSafeArea()
                    .allowsHitTesting(isShowingComments)
                    .onTapGesture { dismissComments() }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: isShowingComments)

                landscapeFloatingDrawer(width: drawerWidth, containerWidth: containerSize.width)
            }
        }
        .clipped()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
            containerSize = newSize
        }
        .sheet(isPresented: portraitSheetBinding) {
            CommentTreeView(
                story: story,
                comments: comments,
                canSwapSide: false,
                commentsSide: commentsSide,
                onSwapSide: nil,
                onClose: { isShowingComments = false }
            )
            .presentationDetents([.fraction(0.68), .large], selection: $portraitSheetDetent)
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(24)
            .presentationBackgroundInteraction(.enabled(upThrough: .fraction(0.68)))
        }
        .navigationTitle(story.domain ?? "Hacker News")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            if story.url != nil {
                ToolbarItem(placement: .principal) {
                    Picker("Mode", selection: $readerMode) {
                        Text("Reader").tag(ReaderDisplayMode.reader)
                        Text("Full Page").tag(ReaderDisplayMode.webArchive)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 190)
                    .disabled(!hasWebArchive)
                }
            }
            commentsToolbarItem
        }
        .userActivity("\(Bundle.main.bundleIdentifier ?? "com.example.threadbare").viewStory") { activity in
            activity.title = story.title
            activity.webpageURL = story.url ?? story.hackerNewsWebURL
            activity.userInfo = ["storyID": story.id]
            activity.isEligibleForHandoff = true
        }
        .task(id: story.id) {
            await loadAndCacheCommentsOfflineFirst()
        }
    }

    private func landscapeFloatingDrawer(width: CGFloat, containerWidth: CGFloat) -> some View {
        let trailingClearance: CGFloat = commentsSide == .trailing ? 72 : 12
        let leadingClearance: CGFloat = commentsSide == .leading ? 12 : 12
        let hiddenOffset: CGFloat = commentsSide == .leading
            ? -(width + leadingClearance + 24)
            : (width + trailingClearance + 24)
        let effectiveWidth = min(width, max(280, containerWidth - leadingClearance - trailingClearance))
        let activeOffset = isShowingComments ? headerDragOffset : hiddenOffset

        return CommentTreeView(
            story: story,
            comments: comments,
            canSwapSide: true,
            commentsSide: commentsSide,
            onSwapSide: { swapCommentsSide() },
            onClose: { dismissComments() },
            headerDragGesture: AnyGesture(headerSwipeDismissGesture.map { _ in () })
        )
        .frame(width: effectiveWidth)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(isShowingComments ? 0.38 : 0), radius: 22, x: 0, y: 8)
        .padding(.vertical, 10)
        .padding(.leading, commentsSide == .leading ? leadingClearance : 0)
        .padding(.trailing, commentsSide == .trailing ? trailingClearance : 0)
        .offset(x: activeOffset)
        .allowsHitTesting(isShowingComments)
        .accessibilityHidden(!isShowingComments)
        .animation(reduceMotion ? nil : drawerSpring, value: isShowingComments)
        .animation(reduceMotion ? nil : .interactiveSpring(), value: headerDragOffset)
    }

    private var headerSwipeDismissGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .updating($headerDragOffset) { value, state, _ in
                let delta = value.translation.width
                if commentsSide == .leading && delta < 0 {
                    state = delta
                } else if commentsSide == .trailing && delta > 0 {
                    state = delta
                }
            }
            .onEnded { value in
                let delta = value.translation.width
                let predicted = value.predictedEndTranslation.width
                let shouldDismiss = (commentsSide == .leading && (delta < -80 || predicted < -140))
                    || (commentsSide == .trailing && (delta > 80 || predicted > 140))
                if shouldDismiss {
                    dismissComments()
                }
            }
    }

    private func dismissComments() {
        performAnimated {
            isShowingComments = false
        }
    }

    private func swapCommentsSide() {
        guard !isSwappingSide else { return }
        if reduceMotion {
            commentsSide = commentsSide.toggled
            return
        }
        isSwappingSide = true
        withAnimation(.easeIn(duration: 0.16)) {
            isShowingComments = false
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(175))
            var noAnimation = Transaction()
            noAnimation.disablesAnimations = true
            withTransaction(noAnimation) {
                commentsSide = commentsSide.toggled
            }
            withAnimation(drawerSpring) {
                isShowingComments = true
            }
            isSwappingSide = false
        }
    }

    @ToolbarContentBuilder
    private var commentsToolbarItem: some ToolbarContent {
        if #available(iOS 27.0, *) {
            ToolbarItem(placement: .primaryAction) {
                commentsToggleControl
            }
            .visibilityPriority(.high)
        } else {
            ToolbarItem(placement: .primaryAction) {
                commentsToggleControl
            }
        }
    }

    private var commentsToggleControl: some View {
        Button {
            performAnimated {
                isShowingComments.toggle()
            }
        } label: {
            Label(
                isShowingComments ? "Hide Comments" : "Comments (\(displayedCommentCount))",
                systemImage: isShowingComments ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right"
            )
        }
        .contextMenu {
            if isLandscapeWide {
                Button { openComments(on: .leading) } label: {
                    Label("Open Comments on Left", systemImage: "sidebar.left")
                }
                Button { openComments(on: .trailing) } label: {
                    Label("Open Comments on Right", systemImage: "sidebar.right")
                }
            }
        }
    }
}

private extension DuoStoryDetailView {
    func openComments(on side: CommentsPaneSide) {
        if isShowingComments && commentsSide != side {
            swapCommentsSide()
            return
        }
        var noAnimation = Transaction()
        noAnimation.disablesAnimations = true
        withTransaction(noAnimation) {
            commentsSide = side
        }
        performAnimated {
            isShowingComments = true
        }
    }

    func performAnimated(_ updates: @escaping () -> Void) {
        if reduceMotion {
            updates()
        } else {
            withAnimation(drawerSpring, updates)
        }
    }

    func loadAndCacheCommentsOfflineFirst() async {
        if let cached = try? await container.repository.fetchComments(for: story.id), !cached.isEmpty {
            comments = cached
        } else {
            comments = []
        }

        if let fresh = try? await container.algolia.fetchCommentTree(
            storyID: story.id,
            maxComments: container.downloadSettings.maxCommentsPerStory
        ), !fresh.isEmpty {
            comments = fresh
            try? await container.repository.saveComments(fresh, for: story.id)
        }
    }
}
