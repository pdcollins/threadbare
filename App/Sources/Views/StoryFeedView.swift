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
        case offlineOnly = "Offline"
        case bookmarked = "Saved"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let progress = container.activeSyncProgress {
                HStack(spacing: 10) {
                    ProgressView(value: Double(progress.completed), total: Double(max(1, progress.total)))
                        .tint(.orange)
                        .frame(maxWidth: 110)
                    Text("Flight Pack \(progress.completed)/\(progress.total)")
                        .font(.caption.weight(.medium).monospacedDigit())
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial)
            }

            Picker("Filter", selection: $filterMode) {
                ForEach(FeedFilter.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            List(stories, selection: $selectedStory) { story in
                NavigationLink(value: story) {
                    StoryRowView(
                        story: story,
                        readingMinutes: readingMinutesByStoryID[story.id]
                    )
                }
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 14))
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
            .listStyle(.plain)
            .refreshable {
                await refreshFromNetwork()
            }
        }
        .navigationTitle(selectedFeed.displayName)
        .searchable(text: $searchText, prompt: "Search Offline & HN")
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
            let offlineMatches = (try? await container.repository.searchOfflineStories(query: trimmed)) ?? []
            guard !Task.isCancelled else { return }
            stories = offlineMatches
            await loadReadingMinutes(for: offlineMatches)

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
        var interactiveSettings = container.downloadSettings
        interactiveSettings.wifiOnly = false
        interactiveSettings.respectLowDataMode = false
        _ = try? await container.syncCoordinator.archiveSingleStory(
            story,
            settings: interactiveSettings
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

    private var compactAge: String {
        let seconds = max(0, Int(Date.now.timeIntervalSince(story.createdAt)))
        if seconds < 3600 { return "\(max(1, seconds / 60))m" }
        if seconds < 86_400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86_400)d"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Line 1: Editorial publisher eyebrow + compact age + subtle bookmark/offline status
            HStack(spacing: 6) {
                Text((story.domain ?? "Hacker News").uppercased())
                    .font(.caption2.weight(.bold))
                    .tracking(0.6)
                    .foregroundStyle(story.domain == nil ? Color.orange : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if story.isBookmarked {
                    Image(systemName: "bookmark.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                }

                offlineIndicator

                Text(compactAge)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            // Line 2: Clean editorial headline
            Text(story.title)
                .font(.system(.headline, design: .serif, weight: .semibold))
                .lineSpacing(2)
                .lineLimit(3)
                .foregroundStyle(story.isRead ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)

            // Line 3: Compact non-wrapping metadata footer
            HStack(spacing: 12) {
                HStack(spacing: 3) {
                    Image(systemName: "arrowtriangle.up.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(.orange.opacity(0.85))
                    Text("\(story.score)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

                HStack(spacing: 3) {
                    Image(systemName: "bubble.right")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text("\(story.commentCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

                if let readingMinutes {
                    Text("\(readingMinutes)m read")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(story.title), \(story.domain ?? "Hacker News"), \(story.offlineStatus.badgeLabel)")
        .accessibilityCustomContent("Points", "\(story.score) points")
        .accessibilityCustomContent("Comments", "\(story.commentCount) comments")
        .accessibilityCustomContent("Author", story.author)
        .accessibilityCustomContent("Posted", story.createdAt.formatted(.relative(presentation: .named)))
    }

    @ViewBuilder
    private var offlineIndicator: some View {
        switch story.offlineStatus {
        case .downloading:
            ProgressView()
                .controlSize(.mini)
        case .pdfCached:
            Image(systemName: "doc.fill")
                .font(.caption2)
                .foregroundStyle(.green)
        case .readerCached, .webArchiveCached:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption2)
                .foregroundStyle(.green)
        case .commentsOnlyPaywalled:
            Image(systemName: "bubble.left.fill")
                .font(.caption2)
                .foregroundStyle(.orange.opacity(0.8))
        case .notDownloaded, .failed:
            EmptyView()
        }
    }
}
