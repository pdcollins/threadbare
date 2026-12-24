import ArticleArchiver
import AudioReader
import HNCore
import SwiftUI
import UIKit

enum FeedFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case offlineOnly = "Offline"
    case bookmarked = "Bookmarked"
    var id: String { rawValue }
}

struct StoryFeedView: View {
    @Binding var selectedFeed: FeedType
    @Binding var selectedStory: Story?
    @Binding var searchText: String
    var isSplitSidebar: Bool = false

    @Environment(AppContainer.self) private var container
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isStandardCompactPhone) private var isStandardCompactPhone
    @State private var stories: [Story] = []
    @State private var readingMinutesByStoryID: [Int: Int] = [:]
    @State private var searchTask: Task<Void, Never>?
    @State private var filterMode: FeedFilter = .all
    @State private var isRefreshing = false
    @State private var isLoadingMore = false
    @State private var hasMorePages = true
    @State private var sharePayload: ShareSheetPayload?
    @Namespace private var filterPillNamespace

    private var displayedStories: [Story] {
        if !stories.isEmpty { return stories }
        if filterMode == .all && searchText.trimmingCharacters(in: .whitespaces).isEmpty {
            return container.cachedFeedStories[selectedFeed] ?? []
        }
        return []
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            VStack(spacing: 0) {
                feedHeaderBar(scrollProxy: scrollProxy)

                List {
                    ForEach(displayedStories) { story in
                        storyRow(for: story)
                            .id(story.id)
                            .onAppear {
                                loadNextPageIfNeeded(currentStory: story)
                            }
                    }
                    if filterMode == .all && searchText.trimmingCharacters(in: .whitespaces).isEmpty && container.isOnline && hasMorePages && !displayedStories.isEmpty {
                        HStack {
                            Spacer()
                            if isLoadingMore { ProgressView().controlSize(.small) } else { Color.clear.frame(height: 1) }
                            Spacer()
                        }
                        .listRowSeparator(.hidden)
                        .onAppear { Task { await loadNextPage() } }
                    }
                }
                .listStyle(.plain)
                .refreshable { await refreshFromNetwork(animated: true) }
            }
            .onChange(of: selectedFeed) { _, _ in
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(60))
                    scrollToTop(using: scrollProxy)
                }
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .searchable(text: $searchText, prompt: "Search")
        .toolbar {
            if isStandardCompactPhone {
                ToolbarItem(placement: .topBarLeading) { feedTitleMenu(showChevron: true) }
            } else if !isSplitSidebar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Feed", selection: $selectedFeed) { ForEach(FeedType.allCases) { Text($0.displayName).tag($0) } }
                    } label: { Label(selectedFeed.displayName, systemImage: "line.3.horizontal.decrease.circle") }
                }
            }
        }
        .task(id: selectedFeed) {
            container.activeFeed = selectedFeed
            hasMorePages = true
            if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if stories.isEmpty { performSearch(query: searchText) } else { await refreshDisplayedStoryStatesFromDisk() }
                return
            }
            await reloadLocal(preserveOrder: false, animated: false)
            if !container.loadedFeedsInSession.contains(selectedFeed) || stories.isEmpty {
                container.loadedFeedsInSession.insert(selectedFeed)
                await refreshFromNetwork(animated: !stories.isEmpty)
            }
        }
        .onChange(of: filterMode) { _, _ in
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Task { await reloadLocal(preserveOrder: false, animated: true) }
            } else { performSearch(query: searchText) }
        }
        .onChange(of: container.libraryRevision) { _, _ in
            if searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                Task { await reloadLocal(preserveOrder: filterMode == .all, animated: filterMode != .all) }
            } else { Task { await refreshDisplayedStoryStatesFromDisk() } }
        }
        .onChange(of: container.downloadSettings.searchLookbackWindow) { _, _ in
            if !searchText.trimmingCharacters(in: .whitespaces).isEmpty { performSearch(query: searchText) }
        }
        .onChange(of: container.downloadSettings.hideReadStories) { _, _ in
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { Task { await reloadLocal(preserveOrder: false, animated: true) } }
        }
        .onChange(of: searchText) { _, newValue in performSearch(query: newValue) }
        .sheet(item: $sharePayload) { ActivityShareSheet(items: $0.items).presentationDetents([.medium, .large]) }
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
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button { Task { await toggleReadState(story) } } label: {
                    Label(story.isRead ? "Unread" : "Read", systemImage: story.isRead ? "envelope.badge" : "checkmark.circle")
                }.tint(.blue)
                Button { container.enqueueForListening(story) } label: { Label("Queue Audio", systemImage: "headphones") }.tint(.indigo)
            }
            .swipeActions(edge: .leading) {
                Button { Task { await toggleBookmark(story) } } label: {
                    Label(story.isBookmarked ? "Unsave" : "Bookmark", systemImage: story.isBookmarked ? "bookmark.slash" : "bookmark")
                }.tint(.orange)
            }
            .accessibilityAction(named: "Save for Offline Reading") { Task { await container.archiveStoryImmediately(story) } }
            .accessibilityAction(named: story.isBookmarked ? "Remove Bookmark" : "Bookmark Story") { Task { await toggleBookmark(story) } }
            .accessibilityAction(named: "Listen") { container.startListening(to: story) }
    }

    @ViewBuilder
    private func rowButton(for story: Story) -> some View {
        let shouldForceRetry = story.offlineStatus == .failed || story.offlineStatus == .commentsOnlyPaywalled
        if isSplitSidebar {
            StoryRowView(
                story: story,
                readingMinutes: readingMinutesByStoryID[story.id],
                stageBox: container.stageAnimator.box(for: story.id),
                processingSymbolName: container.processingSymbolName,
                onQuickDownload: { Task { await container.archiveStoryImmediately(story, force: shouldForceRetry) } },
                onSelectStory: { selectedStory = story }
            )
        } else {
            NavigationLink(value: story) {
                StoryRowView(
                    story: story,
                    readingMinutes: readingMinutesByStoryID[story.id],
                    stageBox: container.stageAnimator.box(for: story.id),
                    processingSymbolName: container.processingSymbolName,
                    onQuickDownload: { Task { await container.archiveStoryImmediately(story, force: shouldForceRetry) } }
                )
            }
        }
    }

    @ViewBuilder
    private func storyContextMenu(for story: Story) -> some View {
        let shareURL = story.url ?? story.hackerNewsWebURL
        Button {
            ReaderWebViewPool.shared.invalidate(for: story.id)
            Task { await container.archiveStoryImmediately(story, force: true) }
        } label: {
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
            Button { openURL(articleURL) } label: { Label("Open Link in Browser", systemImage: "safari") }
        }
        Button { openURL(story.hackerNewsWebURL) } label: { Label("Open Hacker News in Browser", systemImage: "arrow.up.right.square") }
        if let domain = story.domain, !domain.isEmpty {
            Divider()
            Button(role: .destructive) { muteDomain(domain) } label: { Label("Mute \(domain)", systemImage: "eye.slash") }
        }
    }
}

private extension StoryFeedView {
    @ViewBuilder
    func feedHeaderBar(scrollProxy: ScrollViewProxy) -> some View {
        let onRetapActive = { scrollToTop(using: scrollProxy) }
        if isStandardCompactPhone {
            FeedFilterSegmentedControl(selection: $filterMode, namespace: filterPillNamespace, reduceMotion: reduceMotion, onRetapActive: onRetapActive)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        } else if isSplitSidebar {
            VStack(alignment: .leading, spacing: 8) {
                feedTitleMenu(showChevron: true)
                FeedFilterSegmentedControl(selection: $filterMode, namespace: filterPillNamespace, reduceMotion: reduceMotion, onRetapActive: onRetapActive)
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 8)
        } else {
            HStack(spacing: 10) {
                feedTitleMenu(showChevron: false)
                Rectangle().fill(Color.primary.opacity(0.18)).frame(width: 1, height: 20)
                FeedFilterSegmentedControl(selection: $filterMode, namespace: filterPillNamespace, reduceMotion: reduceMotion, onRetapActive: onRetapActive)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    func feedTitleMenu(showChevron: Bool) -> some View {
        Menu {
            Picker("Feed", selection: $selectedFeed) {
                ForEach(FeedType.allCases) { Text($0.displayName).tag($0) }
            }
        } label: {
            if showChevron {
                HStack(spacing: 5) {
                    Text(selectedFeed.displayName).font(.system(.title2, weight: .bold)).foregroundStyle(.primary)
                    Image(systemName: "chevron.down").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                }
            } else {
                Text(selectedFeed.displayName)
                    .font(.system(.title3, weight: .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(width: 56, alignment: .leading)
            }
        }
        .accessibilityLabel("Current feed: \(selectedFeed.displayName)")
    }

    func scrollToTop(using scrollProxy: ScrollViewProxy) {
        guard let topID = displayedStories.first?.id else { return }
        if reduceMotion { scrollProxy.scrollTo(topID, anchor: .top) } else {
            withAnimation(.easeInOut(duration: 0.35)) { scrollProxy.scrollTo(topID, anchor: .top) }
        }
    }

    func muteDomain(_ domain: String) {
        let clean = domain.lowercased()
        if !container.downloadSettings.mutedDomains.contains(clean) {
            container.downloadSettings.mutedDomains.append(clean)
            container.notifyLibraryChanged()
        }
    }

    func performSearch(query: String) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { Task { await reloadLocal(preserveOrder: false, animated: true) }; return }

        searchTask = Task {
            let cutoff = container.downloadSettings.searchLookbackWindow.cutoffDate()
            let offlineMatches = (try? await container.repository.searchOfflineStories(query: trimmed, since: cutoff)) ?? []
            guard !Task.isCancelled else { return }
            stories = offlineMatches
            await loadReadingMinutes(for: offlineMatches)
            guard filterMode != .offlineOnly else { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            if let onlineMatches = try? await container.algolia.searchStories(query: trimmed, since: cutoff) {
                guard !Task.isCancelled else { return }
                let existingIDs = Set(offlineMatches.map(\.id))
                let rawMerged = offlineMatches + onlineMatches.filter { !existingIDs.contains($0.id) }
                let persisted = (try? await container.repository.fetchStories(byIDs: rawMerged.map(\.id))) ?? [:]
                let merged = rawMerged.map { persisted[$0.id] ?? $0 }
                stories = merged
                await loadReadingMinutes(for: merged)
            }
        }
    }

    func refreshDisplayedStoryStatesFromDisk() async {
        guard !stories.isEmpty else { return }
        let persisted = (try? await container.repository.fetchStories(byIDs: stories.map(\.id))) ?? [:]
        stories = stories.map { persisted[$0.id] ?? $0 }
        await loadReadingMinutes(for: stories)
    }

    func toggleBookmark(_ story: Story) async {
        _ = try? await container.repository.toggleBookmark(storyID: story.id)
        await reloadLocal(preserveOrder: filterMode == .all, animated: filterMode != .all)
    }

    func toggleReadState(_ story: Story) async {
        try? await container.repository.markRead(storyID: story.id, isRead: !story.isRead)
        await reloadLocal(preserveOrder: filterMode == .all, animated: false)
    }

    func loadNextPageIfNeeded(currentStory: Story) {
        guard filterMode == .all, searchText.trimmingCharacters(in: .whitespaces).isEmpty,
              container.isOnline, hasMorePages, !isLoadingMore, !isRefreshing else { return }
        let list = displayedStories
        guard let idx = list.firstIndex(where: { $0.id == currentStory.id }), idx >= max(0, list.count - 5) else { return }
        Task { await loadNextPage() }
    }

    func loadNextPage() async {
        guard filterMode == .all, searchText.trimmingCharacters(in: .whitespaces).isEmpty,
              container.isOnline, hasMorePages, !isLoadingMore, !isRefreshing else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let targetFeed = selectedFeed
        if let updated = try? await container.syncCoordinator.fetchNextFeedPage(targetFeed, loadedCount: displayedStories.count, pageSize: 30),
           !updated.isEmpty, selectedFeed == targetFeed {
            let mutedSet = Set(container.downloadSettings.mutedDomains.map { $0.lowercased() })
            let filtered = mutedSet.isEmpty ? updated : updated.filter { story in
                guard let domain = story.domain?.lowercased() else { return true }
                return !mutedSet.contains(domain)
            }
            stories = filtered
            container.cachedFeedStories[targetFeed] = filtered
            await loadReadingMinutes(for: filtered)
        }
        hasMorePages = await container.syncCoordinator.hasMoreFeedPages(for: targetFeed, loadedCount: stories.count)
    }

    func reloadLocal(preserveOrder: Bool = false, animated: Bool = false) async {
        let limit = max(60, stories.count)
        let fetched = (try? await container.repository.fetchStories(
            feed: filterMode == .bookmarked ? nil : selectedFeed,
            onlyOfflineReady: filterMode == .offlineOnly,
            onlyBookmarked: filterMode == .bookmarked,
            hideRead: container.downloadSettings.hideReadStories && filterMode != .bookmarked,
            mutedDomains: container.downloadSettings.mutedDomains,
            limit: limit
        )) ?? []

        let resolved: [Story]
        if preserveOrder, !stories.isEmpty {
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

    func loadReadingMinutes(for list: [Story]) async {
        let ids = list.map(\.id)
        readingMinutesByStoryID = (try? await container.repository.fetchEstimatedReadingMinutes(storyIDs: ids)) ?? [:]
    }

    func refreshFromNetwork(animated: Bool = true) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let targetFeed = selectedFeed
        _ = try? await container.syncCoordinator.refreshFeed(targetFeed, limit: 30)
        hasMorePages = await container.syncCoordinator.hasMoreFeedPages(for: targetFeed, loadedCount: 30)
        await reloadLocal(preserveOrder: false, animated: animated)
    }
}
