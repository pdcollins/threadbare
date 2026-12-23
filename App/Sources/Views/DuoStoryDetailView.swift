import HNCore
import SwiftUI

/// Signature iPhone Duo detail view:
/// - In iPhone Duo book pose (or wide inner display): displays Offline Article on the left
///   and HN Comments on the right, cleanly aligned to the hinge via `ArrangementView(.split)` on iOS 27.1+.
/// - On compact screens (outer display or standard iPhone): switches cleanly between Article and Comments.
struct DuoStoryDetailView: View {
    let story: Story

    @Environment(AppContainer.self) private var container
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var selectedTab: DetailPane = .article
    @State private var comments: [Comment] = []

    enum DetailPane: String, CaseIterable, Identifiable {
        case article = "Article"
        case comments = "Comments"
        var id: String { rawValue }
    }

    var body: some View {
        Group {
            if horizontalSizeClass == .regular {
                splitDualPane
            } else {
                compactSinglePane
            }
        }
        .navigationTitle(story.domain ?? "Hacker News")
        .navigationBarTitleDisplayMode(.inline)
        .userActivity("\(Bundle.main.bundleIdentifier ?? "com.example.threadbare").viewStory") { activity in
            activity.title = story.title
            activity.webpageURL = story.url ?? story.hackerNewsWebURL
            activity.userInfo = ["storyID": story.id]
            activity.isEligibleForHandoff = true
        }
        .task(id: story.id) {
            await loadCommentsOfflineFirst()
        }
    }

    @ViewBuilder
    private var splitDualPane: some View {
        if #available(iOS 27.1, *) {
            ArrangementView {
                ArticleReaderView(story: story, comments: comments)
                    .splitArrangementLayoutRatio(minHorizontal: 0.4, idealHorizontal: 0.55)
            } secondary: {
                CommentTreeView(story: story, comments: comments)
            }
            .arrangementViewStyle(.split)
        } else {
            GeometryReader { proxy in
                HStack(spacing: 0) {
                    ArticleReaderView(story: story, comments: comments)
                        .frame(width: proxy.size.width * 0.55)
                    Divider()
                    CommentTreeView(story: story, comments: comments)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private var compactSinglePane: some View {
        VStack(spacing: 0) {
            Picker("View", selection: $selectedTab) {
                ForEach(DetailPane.allCases) { pane in
                    Text(pane.rawValue).tag(pane)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)

            if selectedTab == .article {
                ArticleReaderView(story: story, comments: comments)
            } else {
                CommentTreeView(story: story, comments: comments)
            }
        }
    }

    private func loadCommentsOfflineFirst() async {
        // 1. Instantly show offline-cached comments (works in Airplane Mode)
        if let cached = try? await container.repository.fetchComments(for: story.id), !cached.isEmpty {
            comments = cached
        } else {
            comments = []
        }

        // 2. Refresh in background when online and persist back to SQLite
        if let fresh = try? await container.algolia.fetchCommentTree(
            storyID: story.id,
            maxComments: container.downloadSettings.maxCommentsPerStory
        ), !fresh.isEmpty {
            comments = fresh
            try? await container.repository.saveComments(fresh, for: story.id)
        }
    }
}
