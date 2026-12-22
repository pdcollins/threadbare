import HNCore
import SwiftUI

struct StoryFeedView: View {
    @Binding var selectedFeed: FeedType
    @Binding var selectedStory: Story?

    @State private var stories: [Story] = []
    @State private var searchText = ""
    @State private var isDownloadingFlightPack = false

    var body: some View {
        List(filteredStories, selection: $selectedStory) { story in
            NavigationLink(value: story) {
                StoryRowView(story: story)
            }
            .swipeActions(edge: .trailing) {
                Button {
                    // Trigger single-story offline archive
                } label: {
                    Label("Save Offline", systemImage: "arrow.down.circle")
                }
                .tint(.blue)
            }
            .accessibilityAction(named: "Save for Offline Reading") {
                // Trigger single-story offline archive
            }
            .accessibilityAction(named: "Open in Safari") {
                // Open story.hackerNewsWebURL
            }
        }
        .navigationTitle(selectedFeed.displayName)
        .searchable(text: $searchText, prompt: "Search HN & Offline Archive")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Picker("Feed", selection: $selectedFeed) {
                        ForEach(FeedType.allCases) { feed in
                            Text(feed.displayName).tag(feed)
                        }
                    }
                } label: {
                    Label(selectedFeed.displayName, systemImage: "line.3.horizontal.decrease.circle")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isDownloadingFlightPack = true
                } label: {
                    Label("Download Flight Pack", systemImage: "airplane.circle")
                }
                .disabled(isDownloadingFlightPack)
            }
        }
        .task(id: selectedFeed) {
            let client = FirebaseHNClient()
            if let ids = try? await client.fetchStoryIDs(for: selectedFeed, limit: 30),
               let fetched = try? await client.fetchStories(ids: ids, feed: selectedFeed) {
                stories = fetched
            }
        }
    }

    private var filteredStories: [Story] {
        guard !searchText.isEmpty else { return stories }
        return stories.filter { $0.title.localizedCaseInsensitiveContains(searchText) }
    }
}

private struct StoryRowView: View {
    let story: Story

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(story.title)
                .font(.headline)
                .foregroundStyle(story.isRead ? .secondary : .primary)

            HStack(spacing: 10) {
                if let domain = story.domain {
                    Text(domain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Label("\(story.score)", systemImage: "arrow.up")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Label("\(story.commentCount)", systemImage: "bubble.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(story.offlineStatus.badgeLabel)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.thinMaterial, in: Capsule())
            }
        }
        .padding(.vertical, 4)
        // First-class VoiceOver ergonomics: 1 swipe per story, details on demand
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(story.title), \(story.domain ?? "Hacker News"), \(story.offlineStatus.badgeLabel)")
        .accessibilityCustomContent("Points", "\(story.score) points")
        .accessibilityCustomContent("Comments", "\(story.commentCount) comments")
        .accessibilityCustomContent("Author", story.author)
    }
}
