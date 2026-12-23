import ArticleArchiver
import AudioReader
import HNCore
import SwiftUI
import UIKit

struct StoryFeedView: View {
    @Binding var selectedFeed: FeedType
    @Binding var selectedStory: Story?
    var isSplitSidebar: Bool = false

    @Environment(AppContainer.self) private var container
    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.openURL) private var openURL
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
            Picker("Filter", selection: $filterMode) {
                ForEach(FeedFilter.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if let progress = container.activeSyncProgress {
                activeSyncBanner(progress)
            }

            List(stories) { story in
                storyRow(for: story)
            }
            .listStyle(.plain)
            .refreshable { await refreshFromNetwork() }
        }
        .navigationTitle(selectedFeed.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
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
        }
        .task(id: selectedFeed) {
            container.activeFeed = selectedFeed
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

    private func storyRow(for story: Story) -> some View {
        rowButton(for: story)
            .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 14))
            .listRowBackground(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSplitSidebar && selectedStory?.id == story.id
                        ? Color(.secondarySystemFill)
                        : Color.clear)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
            )
            .contextMenu { storyContextMenu(for: story) }
            .swipeActions(edge: .trailing) {
                Button { Task { await container.archiveStoryImmediately(story) } } label: {
                    Label("Save Offline", systemImage: "arrow.down.circle")
                }
                .tint(.blue)
            }
            .swipeActions(edge: .leading) {
                Button { Task { await toggleBookmark(story) } } label: {
                    Label(
                        story.isBookmarked ? "Unsave" : "Bookmark",
                        systemImage: story.isBookmarked ? "bookmark.slash" : "bookmark"
                    )
                }
                .tint(.orange)
            }
            .accessibilityAction(named: "Save for Offline Reading") {
                Task { await container.archiveStoryImmediately(story) }
            }
            .accessibilityAction(named: story.isBookmarked ? "Remove Bookmark" : "Bookmark Story") {
                Task { await toggleBookmark(story) }
            }
            .accessibilityAction(named: "Listen Offline") {
                Task { await listenToStory(story) }
            }
    }

    @ViewBuilder
    private func rowButton(for story: Story) -> some View {
        if isSplitSidebar {
            StoryRowView(
                story: story,
                readingMinutes: readingMinutesByStoryID[story.id],
                syncStage: container.storySyncStages[story.id],
                onQuickDownload: { Task { await container.archiveStoryImmediately(story) } },
                onSelectStory: { selectedStory = story }
            )
        } else {
            NavigationLink(value: story) {
                StoryRowView(
                    story: story,
                    readingMinutes: readingMinutesByStoryID[story.id],
                    syncStage: container.storySyncStages[story.id],
                    onQuickDownload: { Task { await container.archiveStoryImmediately(story) } }
                )
            }
        }
    }

    private func activeSyncBanner(_ progress: SyncProgress) -> some View {
        let isOfflineProcessing = progress.phase == .processing
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: isOfflineProcessing ? "sparkles" : "arrow.down.circle.fill")
                    .font(.caption)
                    .foregroundStyle(isOfflineProcessing ? .blue : .orange)
                Text(isOfflineProcessing
                    ? "Offline Ready · Processing \(progress.completed)/\(progress.total)"
                    : "Downloading \(progress.completed)/\(progress.total)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                Text(progress.currentTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Cancel") { container.cancelFlightPackDownload() }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
                    .foregroundStyle(isOfflineProcessing ? .blue : .orange)
            }
            ProgressView(value: Double(progress.completed), total: Double(max(1, progress.total)))
                .tint(isOfflineProcessing ? .blue : .orange)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground))
    }

    @ViewBuilder
    private func storyContextMenu(for story: Story) -> some View {
        let shareURL = story.url ?? story.hackerNewsWebURL
        Button { Task { await container.archiveStoryImmediately(story, force: true) } } label: {
            Label(story.offlineStatus.isAvailableOffline ? "Re-download Offline" : "Download for Offline", systemImage: "arrow.down.circle")
        }
        Button { Task { await toggleBookmark(story) } } label: {
            Label(story.isBookmarked ? "Remove Bookmark" : "Bookmark", systemImage: story.isBookmarked ? "bookmark.slash" : "bookmark")
        }
        Button { Task { await listenToStory(story) } } label: {
            Label("Listen Offline", systemImage: "headphones")
        }
        Divider()
        ShareLink(item: shareURL) { Label("Share Link", systemImage: "square.and.arrow.up") }
        Button { UIPasteboard.general.url = shareURL } label: { Label("Copy Link", systemImage: "doc.on.doc") }
        if let articleURL = story.url {
            Button { openURL(articleURL) } label: { Label("Open in Safari", systemImage: "safari") }
        }
        Button { openURL(story.hackerNewsWebURL) } label: { Label("Open on Hacker News", systemImage: "arrow.up.right.square") }
        if let domain = story.domain, !domain.isEmpty {
            Divider()
            Button(role: .destructive) { muteDomain(domain) } label: { Label("Mute \(domain)", systemImage: "eye.slash") }
        }
    }

    private func muteDomain(_ domain: String) {
        let clean = domain.lowercased()
        if !container.downloadSettings.mutedDomains.contains(clean) {
            container.downloadSettings.mutedDomains.append(clean)
            container.notifyLibraryChanged()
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
