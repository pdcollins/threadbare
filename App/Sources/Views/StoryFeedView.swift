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
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var stories: [Story] = []
    @State private var readingMinutesByStoryID: [Int: Int] = [:]
    @State private var searchText = ""
    @State private var searchTask: Task<Void, Never>?
    @State private var filterMode: FeedFilter = .all
    @State private var isRefreshing = false
    @State private var sharePayload: ShareSheetPayload?

    enum FeedFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case offlineOnly = "Offline"
        case bookmarked = "Saved"
        var id: String { rawValue }
    }

    private var displayedStories: [Story] {
        if !stories.isEmpty { return stories }
        if filterMode == .all && searchText.trimmingCharacters(in: .whitespaces).isEmpty {
            return container.cachedFeedStories[selectedFeed] ?? []
        }
        return []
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

            List(displayedStories) { story in
                storyRow(for: story)
            }
            .listStyle(.plain)
            .animation(
                reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
                value: displayedStories.map(\.id)
            )
            .refreshable { await refreshFromNetwork(animated: true) }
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
            await reloadLocal(preserveOrder: false, animated: false)
            // Only auto-refresh a feed on its first load in this session (or if empty) so posts
            // never silently reorder while the user is reading unless they manually pull to refresh.
            if !container.loadedFeedsInSession.contains(selectedFeed) || stories.isEmpty {
                container.loadedFeedsInSession.insert(selectedFeed)
                await refreshFromNetwork(animated: !stories.isEmpty)
            }
        }
        .onChange(of: filterMode) { _, _ in
            Task { await reloadLocal(preserveOrder: false, animated: true) }
        }
        .onChange(of: container.libraryRevision) { _, _ in
            if searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                Task { await reloadLocal(preserveOrder: filterMode == .all, animated: filterMode != .all) }
            }
        }
        .onChange(of: searchText) { _, newValue in
            performSearch(query: newValue)
        }
        .sheet(item: $sharePayload) { payload in
            ActivityShareSheet(items: payload.items)
                .presentationDetents([.medium, .large])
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
            .accessibilityAction(named: "Listen") {
                container.startListening(to: story)
            }
    }

    @ViewBuilder
    private func rowButton(for story: Story) -> some View {
        if isSplitSidebar {
            StoryRowView(
                story: story,
                readingMinutes: readingMinutesByStoryID[story.id],
                stageBox: container.stageAnimator.box(for: story.id),
                processingSymbolName: container.processingSymbolName,
                onQuickDownload: { Task { await container.archiveStoryImmediately(story) } },
                onSelectStory: { selectedStory = story }
            )
        } else {
            NavigationLink(value: story) {
                StoryRowView(
                    story: story,
                    readingMinutes: readingMinutesByStoryID[story.id],
                    stageBox: container.stageAnimator.box(for: story.id),
                    processingSymbolName: container.processingSymbolName,
                    onQuickDownload: { Task { await container.archiveStoryImmediately(story) } }
                )
            }
        }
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
        Menu {
            Button { container.startListening(to: story) } label: { Label("Listen Now", systemImage: "play.circle") }
            Button { container.enqueueForListening(story) } label: { Label("Add to Queue", systemImage: "text.badge.plus") }
        } label: {
            Label("Listen", systemImage: "headphones")
        }
        Divider()
        Button { sharePayload = ShareSheetPayload(items: [shareURL]) } label: { Label("Share Link", systemImage: "square.and.arrow.up") }
        Button { UIPasteboard.general.url = shareURL } label: { Label("Copy Link", systemImage: "doc.on.doc") }
        if let articleURL = story.url {
            Button { openURL(articleURL) } label: { Label("Open Article in Browser", systemImage: "safari") }
        }
        Button { openURL(story.hackerNewsWebURL) } label: { Label("Open Hacker News in Browser", systemImage: "arrow.up.right.square") }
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
            Task { await reloadLocal(preserveOrder: false, animated: true) }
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
        await reloadLocal(preserveOrder: filterMode == .all, animated: filterMode != .all)
    }

    private func reloadLocal(preserveOrder: Bool = false, animated: Bool = false) async {
        let fetched = (try? await container.repository.fetchStories(
            feed: filterMode == .bookmarked ? nil : selectedFeed,
            onlyOfflineReady: filterMode == .offlineOnly,
            onlyBookmarked: filterMode == .bookmarked,
            mutedDomains: container.downloadSettings.mutedDomains
        )) ?? []

        let resolved: [Story]
        if preserveOrder, !stories.isEmpty {
            // Update statuses, scores, bookmarks, and read flags in-place without reordering visible rows.
            let byID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) })
            let updatedExisting = stories.compactMap { byID[$0.id] }
            let existingIDs = Set(updatedExisting.map(\.id))
            let newTrailing = fetched.filter { !existingIDs.contains($0.id) }
            resolved = updatedExisting + newTrailing
        } else {
            resolved = fetched
        }

        if animated && !reduceMotion {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                stories = resolved
            }
        } else {
            stories = resolved
        }
        if filterMode == .all {
            container.cachedFeedStories[selectedFeed] = resolved
        }
        await loadReadingMinutes(for: resolved)
    }

    private func loadReadingMinutes(for list: [Story]) async {
        let ids = list.map(\.id)
        readingMinutesByStoryID = (try? await container.repository.fetchEstimatedReadingMinutes(storyIDs: ids)) ?? [:]
    }

    private func refreshFromNetwork(animated: Bool = true) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        _ = try? await container.syncCoordinator.refreshFeed(selectedFeed, limit: 50)
        await reloadLocal(preserveOrder: false, animated: animated)
    }
}
