import ArticleArchiver
import AudioReader
import HNCore
import SwiftUI

struct StoryFeedView: View {
    @Binding var selectedFeed: FeedType
    @Binding var selectedStory: Story?

    @Environment(AppContainer.self) private var container
    @Environment(AudioReaderController.self) private var audioReader
    @State private var stories: [Story] = []
    @State private var readingMinutesByStoryID: [Int: Int] = [:]
    @State private var searchText = ""
    @State private var searchTask: Task<Void, Never>?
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
                    StoryRowView(
                        story: story,
                        readingMinutes: readingMinutesByStoryID[story.id]
                    )
                }
                .swipeActions(edge: .trailing) {
                    Button {
                        Task { await archiveStory(story) }
                    } label: {
                        Label("Save Offline", systemImage: "arrow.down.circle")
                    }
                    .tint(.blue)
                }
                .swipeActions(edge: .leading) {
                    Button {
                        Task { await toggleBookmark(story) }
                    } label: {
                        Label(
                            story.isBookmarked ? "Unsave" : "Bookmark",
                            systemImage: story.isBookmarked ? "bookmark.slash" : "bookmark"
                        )
                    }
                    .tint(.orange)
                }
                .accessibilityAction(named: "Save for Offline Reading") {
                    Task { await archiveStory(story) }
                }
                .accessibilityAction(named: story.isBookmarked ? "Remove Bookmark" : "Bookmark Story") {
                    Task { await toggleBookmark(story) }
                }
                .accessibilityAction(named: "Listen Offline") {
                    Task { await listenToStory(story) }
                }
            }
            .refreshable {
                await refreshFromNetwork()
            }
        }
        .navigationTitle(selectedFeed.displayName)
        .searchable(text: $searchText, prompt: "Search Offline & HN (Algolia)")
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
            flightPackToolbarItem
        }
        .task(id: selectedFeed) {
            await reloadLocal()
            await refreshFromNetwork()
        }
        .onChange(of: filterMode) { _, _ in
            Task { await reloadLocal() }
        }
        .onChange(of: container.libraryRevision) { _, _ in
            if searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                Task { await reloadLocal() }
            }
        }
        .onChange(of: searchText) { _, newValue in
            performSearch(query: newValue)
        }
    }

    @ToolbarContentBuilder
    private var flightPackToolbarItem: some ToolbarContent {
        if #available(iOS 27.0, *) {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    container.triggerFlightPackDownload()
                } label: {
                    Label("Download Flight Pack", systemImage: "airplane.circle")
                }
                .disabled(container.activeSyncProgress != nil)
            }
            .visibilityPriority(.high)
        } else {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    container.triggerFlightPackDownload()
                } label: {
                    Label("Download Flight Pack", systemImage: "airplane.circle")
                }
                .disabled(container.activeSyncProgress != nil)
            }
        }
    }

    private func performSearch(query: String) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            Task { await reloadLocal() }
            return
        }

        searchTask = Task {
            // 1. Instant local SQLite FTS5 search (articles + comments + titles)
            let offlineMatches = (try? await container.repository.searchOfflineStories(query: trimmed)) ?? []
            guard !Task.isCancelled else { return }
            stories = offlineMatches
            await loadReadingMinutes(for: offlineMatches)

            // 2. When not filtering to Offline Only, enrich with online Algolia HN Search
            guard filterMode != .offlineOnly else { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            if let onlineMatches = try? await container.algolia.searchStories(query: trimmed) {
                guard !Task.isCancelled else { return }
                let existingIDs = Set(offlineMatches.map(\.id))
                let merged = offlineMatches + onlineMatches.filter { !existingIDs.contains($0.id) }
                stories = merged
                await loadReadingMinutes(for: merged)
            }
        }
    }

    private func archiveStory(_ story: Story) async {
        _ = try? await container.syncCoordinator.archiveSingleStory(
            story,
            settings: container.downloadSettings
        )
        await reloadLocal()
    }

    private func toggleBookmark(_ story: Story) async {
        _ = try? await container.repository.toggleBookmark(storyID: story.id)
        await reloadLocal()
    }

    private func listenToStory(_ story: Story) async {
        let archive = try? await container.repository.fetchArchive(storyID: story.id)
        let text = archive?.plainText ?? story.textHTML ?? story.title
        audioReader.play(storyTitle: story.title, plainText: text)
    }

    private func reloadLocal() async {
        let fetched = (try? await container.repository.fetchStories(
            feed: filterMode == .bookmarked ? nil : selectedFeed,
            onlyOfflineReady: filterMode == .offlineOnly,
            onlyBookmarked: filterMode == .bookmarked,
            mutedDomains: container.downloadSettings.mutedDomains
        )) ?? []
        stories = fetched
        await loadReadingMinutes(for: fetched)
    }

    private func loadReadingMinutes(for list: [Story]) async {
        let ids = list.map(\.id)
        readingMinutesByStoryID = (try? await container.repository.fetchEstimatedReadingMinutes(storyIDs: ids)) ?? [:]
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
    let readingMinutes: Int?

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

            HStack(spacing: 8) {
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
                Text(story.createdAt, format: .relative(presentation: .numeric))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                if let readingMinutes {
                    Text("\(readingMinutes)m")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(story.offlineStatus.badgeLabel)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        story.offlineStatus.isAvailableOffline ? Color.green.opacity(0.18) : Color.secondary.opacity(0.14),
                        in: Capsule()
                    )
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(story.title), \(story.domain ?? "Hacker News"), \(story.offlineStatus.badgeLabel)")
        .accessibilityCustomContent("Points", "\(story.score) points")
        .accessibilityCustomContent("Comments", "\(story.commentCount) comments")
        .accessibilityCustomContent("Author", story.author)
        .accessibilityCustomContent("Posted", story.createdAt.formatted(.relative(presentation: .named)))
    }
}
