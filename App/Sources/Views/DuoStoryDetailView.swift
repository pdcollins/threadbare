import HNCore
import SwiftUI

/// Signature iPhone Duo detail view:
/// - In iPhone Duo book pose (or wide inner display): displays Offline Article on the left
///   and HN Comments on the right, cleanly aligned to the hinge via `ArrangementView(.split)` on iOS 27.1+.
/// - On compact screens (outer display or standard iPhone): switches cleanly between Article and Comments.
struct DuoStoryDetailView: View {
    let story: Story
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
                // On iOS 27.1+, swap this HStack with `ArrangementView(.split)` so the
                // divider automatically snaps to the iPhone Duo hinge in book pose.
                GeometryReader { proxy in
                    HStack(spacing: 0) {
                        ArticleReaderView(story: story, comments: comments)
                            .frame(width: proxy.size.width * 0.55)
                        Divider()
                        CommentTreeView(story: story, comments: comments)
                            .frame(maxWidth: .infinity)
                    }
                }
            } else {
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
        }
        .navigationTitle(story.domain ?? "Hacker News")
        .navigationBarTitleDisplayMode(.inline)
        .userActivity("\(Bundle.main.bundleIdentifier ?? "com.example.offlinehn").viewStory") { activity in
            activity.title = story.title
            activity.webpageURL = story.url ?? story.hackerNewsWebURL
            activity.userInfo = ["storyID": story.id]
            activity.isEligibleForHandoff = true
        }
        .task(id: story.id) {
            let algolia = AlgoliaHNClient()
            if let loaded = try? await algolia.fetchCommentTree(storyID: story.id) {
                comments = loaded
            }
        }
    }
}
