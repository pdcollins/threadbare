import ArticleArchiver
import HNCore
import SwiftUI

struct StoryFeedView: View {
    @Binding var selectedFeed: FeedType
    @Binding var selectedStory: Story?

    @Environment(AppContainer.self) private var container
    @State private var stories: [Story] = []
    @State private var searchText = ""
    @State private var filterMode: FeedFilter = .all
    @State private var isRefreshing = false

    enum FeedFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case offlineOnly = "Offline Ready"
        case bookmarked = "Saved"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let progress = container.activeSyncProgress {
                HStack(spacing: 10) {
                    ProgressView(value: Double(progress.completed), total: Double(max(1, progress.total)))
                        .frame(maxWidth: 110)
                    Text("Flight Pack: \(progress.completed)/\(progress.total)")
                        .font(.caption.monospacedDigit())
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial)
            }

            Picker("Filter", selection: $filterMode) {
                ForEach(FeedFilter.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 6)

            List(stories, selection: $selectedStory) { story in
                NavigationLink(value: story) {
                    StoryRowView(story: story)
                }
                .swipeActions(edge: .trailing) {
                    Button {
                        Task {
                            _ = try? await container.syncCoordinator.archiveSingleStory(
                                story,
                                settings: container.downloadSettings
                            )
                            await reloadLocal()
                        }
                    } label: {
                        Label("Save Offline", systemImage: "arrow.down.circle")
                    }
                    .tint(.blue)
                }
                .swipeActions(edge: .leading) {
                    Button {
                        Task {
                            _ = try? await container.repository.toggleBookmark(storyID: story.id)
                            await reloadLocal()
                        }
                    } label: {
                        Label(story.isBookmarked ? "Unsave" : "Bookmark", systemImage: story.isBookmarked ? "bookmark.slash" : "bookmark")
                    }
                    .tint(.orange)
                }
                .accessibilityAction(named: "Save for Offline Reading") {
                    Task {
                        _ = try? await container.syncCoordinator.archiveSingleStory(
                            story,
                            settings: container.downloadSettings
                        )
                        await reloadLocal()
                    }
                }
                .accessibilityAction(named: story.isBookmarked ? "Remove Bookmark" : "Bookmark Story") {
                    Task {
                        _ = try? await container.repository.toggleBookmark(storyID: story.id)
                        await reloadLocal()
                    }
                }
            }
            .refreshable {
                await refreshFromNetwork()
            }
        }
        .navigationTitle(selectedFeed.displayName)
        .searchable(text: $searchText, prompt: "Search Offline Articles & Comments")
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
                    container.triggerFlightPackDownload()
                } label: {
                    Label("Download Flight Pack", systemImage: "airplane.circle")
                }
                .disabled(container.activeSyncProgress != nil)
            }
        }
        .task(id: selectedFeed) {
            await reloadLocal()
            await refreshFromNetwork()
        }
        .onChange(of: filterMode) { _, _ in
            Task { await reloadLocal() }
        }
        .onChange(of: searchText) { _, newValue in
            Task {
                if newValue.trimmingCharacters(in: .whitespaces).isEmpty {
                    await reloadLocal()
                } else {
                    stories = (try? await container.repository.searchOfflineStories(query: newValue)) ?? []
                }
            }
        }
    }

    private func reloadLocal() async {
        stories = (try? await container.repository.fetchStories(
            feed: filterMode == .bookmarked ? nil : selectedFeed,
            onlyOfflineReady: filterMode == .offlineOnly,
            onlyBookmarked: filterMode == .bookmarked,
            mutedDomains: container.downloadSettings.mutedDomains
        )) ?? []
    }

    private func refreshFromNetwork() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        _ = try? await container.syncCoordinator.refreshFeed(selectedFeed, limit: 50)
        await reloadLocal()
    }
}

private struct StoryRowView: View {
    let story: Story

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                if story.isBookmarked {
                    Image(systemName: "bookmark.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                }
                Text(story.title)
                    .font(.headline)
                    .foregroundStyle(story.isRead ? .secondary : .primary)
            }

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
                    .background(story.offlineStatus.isAvailableOffline ? Color.green.opacity(0.18) : Color.secondary.opacity(0.14), in: Capsule())
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(story.title), \(story.domain ?? "Hacker News"), \(story.offlineStatus.badgeLabel)")
        .accessibilityCustomContent("Points", "\(story.score) points")
        .accessibilityCustomContent("Comments", "\(story.commentCount) comments")
        .accessibilityCustomContent("Author", story.author)
    }
}
