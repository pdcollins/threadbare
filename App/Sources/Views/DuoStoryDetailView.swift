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

/// Article-first detail view with unified smooth slide-out Comments across all orientations:
/// - Default (all screens & orientations): 100% full-screen Article Reader (never torn down when comments open).
/// - Landscape wide screens (iPhone Duo unfolded landscape / iPad): Comments smoothly slide in/out from
///   either the Left or Right side, with side-swap button and horizontal swipe-to-dismiss.
/// - Portrait screens (both folded 5.4" and unfolded 7.6" portrait): Comments smoothly slide up as a
///   floating bottom sheet (top-to-bottom reading, resizable detents, swipe-down to dismiss, no Left/Right button).
/// - Comments are always cached locally alongside the article in SQLite.
struct DuoStoryDetailView: View {
    let story: Story

    @Environment(AppContainer.self) private var container
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage("commentsPaneSide") private var commentsSideRaw: String = CommentsPaneSide.trailing.rawValue
    @State private var isShowingComments = false
    @State private var isLandscapeWide = false
    @State private var portraitSheetDetent: PresentationDetent = .fraction(0.68)
    @State private var drawerDragOffset: CGFloat = 0
    @State private var comments: [Comment] = []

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

    var body: some View {
        GeometryReader { proxy in
            let landscapeWide = proxy.size.width > proxy.size.height && proxy.size.width >= 640
            let drawerWidth = min(430, max(320, proxy.size.width * 0.43))

            HStack(spacing: 0) {
                if landscapeWide && isShowingComments && commentsSide == .leading {
                    landscapeDrawer(width: drawerWidth, edge: .leading)
                        .transition(.move(edge: .leading))
                }

                ArticleReaderView(story: story, comments: comments)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if landscapeWide && isShowingComments && commentsSide == .trailing {
                    landscapeDrawer(width: drawerWidth, edge: .trailing)
                        .transition(.move(edge: .trailing))
                }
            }
            .animation(
                reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86),
                value: isShowingComments
            )
            .animation(
                reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86),
                value: commentsSide
            )
            .onAppear { isLandscapeWide = landscapeWide }
            .onChange(of: landscapeWide) { _, newValue in
                isLandscapeWide = newValue
            }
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
        .toolbar {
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

    private func landscapeDrawer(width: CGFloat, edge: Edge) -> some View {
        HStack(spacing: 0) {
            if edge == .trailing {
                Divider()
            }
            CommentTreeView(
                story: story,
                comments: comments,
                canSwapSide: true,
                commentsSide: commentsSide,
                onSwapSide: {
                    performAnimated {
                        commentsSide = commentsSide.toggled
                    }
                },
                onClose: {
                    performAnimated {
                        isShowingComments = false
                    }
                }
            )
            .frame(width: width)
            .background(Color(.secondarySystemBackground))
            .offset(x: drawerDragOffset)
            .gesture(drawerDismissGesture(edge: edge))
            if edge == .leading {
                Divider()
            }
        }
        .zIndex(1)
    }

    private func drawerDismissGesture(edge: Edge) -> some Gesture {
        DragGesture(minimumDistance: 24)
            .onChanged { value in
                let horizontal = value.translation.width
                guard abs(horizontal) > abs(value.translation.height) * 1.4 else { return }
                if edge == .leading && horizontal < 0 {
                    drawerDragOffset = horizontal
                } else if edge == .trailing && horizontal > 0 {
                    drawerDragOffset = horizontal
                }
            }
            .onEnded { value in
                let shouldDismiss = (edge == .leading && value.translation.width < -90)
                    || (edge == .trailing && value.translation.width > 90)
                performAnimated {
                    drawerDragOffset = 0
                    if shouldDismiss {
                        isShowingComments = false
                    }
                }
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
                Button {
                    performAnimated {
                        commentsSide = .leading
                        isShowingComments = true
                    }
                } label: {
                    Label("Open Comments on Left", systemImage: "sidebar.left")
                }
                Button {
                    performAnimated {
                        commentsSide = .trailing
                        isShowingComments = true
                    }
                } label: {
                    Label("Open Comments on Right", systemImage: "sidebar.right")
                }
            }
        }
    }

    private func performAnimated(_ updates: @escaping () -> Void) {
        if reduceMotion {
            updates()
        } else {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86), updates)
        }
    }

    private func loadAndCacheCommentsOfflineFirst() async {
        // 1. Instantly show offline-cached comments (works in Airplane Mode)
        if let cached = try? await container.repository.fetchComments(for: story.id), !cached.isEmpty {
            comments = cached
        } else {
            comments = []
        }

        // 2. Refresh in background when online and always cache back to SQLite alongside the article
        if let fresh = try? await container.algolia.fetchCommentTree(
            storyID: story.id,
            maxComments: container.downloadSettings.maxCommentsPerStory
        ), !fresh.isEmpty {
            comments = fresh
            try? await container.repository.saveComments(fresh, for: story.id)
        }
    }
}
