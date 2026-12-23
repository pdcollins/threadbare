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

/// Article-first detail view for standard iPhones AND iPhone Duo:
/// - Default: 100% full-screen Article Reader (zero space stolen by comments).
/// - On demand: smoothly expands HN Comments on either the **Left** or **Right** side
///   (using iOS 27.1+ `ArrangementView(.split)` so the divider snaps to the iPhone Duo hinge
///   in book pose on either side).
/// - On compact screens (5.4" outer display): toggles cleanly between full-screen Article and Comments.
/// - Always caches comments locally alongside the article in SQLite.
struct DuoStoryDetailView: View {
    let story: Story

    @Environment(AppContainer.self) private var container
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage("commentsPaneSide") private var commentsSideRaw: String = CommentsPaneSide.trailing.rawValue
    @State private var isShowingComments = false
    @State private var comments: [Comment] = []

    private var commentsSide: CommentsPaneSide {
        get { CommentsPaneSide(rawValue: commentsSideRaw) ?? .trailing }
        nonmutating set { commentsSideRaw = newValue.rawValue }
    }

    private var displayedCommentCount: Int {
        max(comments.count, story.commentCount)
    }

    var body: some View {
        Group {
            if horizontalSizeClass == .regular {
                regularLayout
            } else {
                compactLayout
            }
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

    @ViewBuilder
    private var regularLayout: some View {
        if isShowingComments {
            if #available(iOS 27.1, *) {
                if commentsSide == .leading {
                    ArrangementView {
                        commentsPaneWithHeader
                            .splitArrangementLayoutRatio(minHorizontal: 0.34, idealHorizontal: 0.42)
                    } secondary: {
                        ArticleReaderView(story: story, comments: comments)
                    }
                    .arrangementViewStyle(.split)
                } else {
                    ArrangementView {
                        ArticleReaderView(story: story, comments: comments)
                            .splitArrangementLayoutRatio(minHorizontal: 0.42, idealHorizontal: 0.58)
                    } secondary: {
                        commentsPaneWithHeader
                    }
                    .arrangementViewStyle(.split)
                }
            } else {
                GeometryReader { proxy in
                    HStack(spacing: 0) {
                        if commentsSide == .leading {
                            commentsPaneWithHeader
                                .frame(width: proxy.size.width * 0.42)
                            Divider()
                            ArticleReaderView(story: story, comments: comments)
                                .frame(maxWidth: .infinity)
                        } else {
                            ArticleReaderView(story: story, comments: comments)
                                .frame(width: proxy.size.width * 0.58)
                            Divider()
                            commentsPaneWithHeader
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
        } else {
            ArticleReaderView(story: story, comments: comments)
        }
    }

    @ViewBuilder
    private var compactLayout: some View {
        if isShowingComments {
            commentsPaneWithHeader
        } else {
            ArticleReaderView(story: story, comments: comments)
        }
    }

    private var commentsPaneWithHeader: some View {
        CommentTreeView(
            story: story,
            comments: comments,
            canSwapSide: horizontalSizeClass == .regular,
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
            if horizontalSizeClass == .regular {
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
            withAnimation(.snappy(duration: 0.25), updates)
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
