import ArticleArchiver
import AudioReader
import HNCore
import Observation
import SwiftUI
import UIKit

enum FeedFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case offlineOnly = "Offline"
    case bookmarked = "Bookmarked"
    var id: String { rawValue }
}

@MainActor
@Observable
final class FeedMultiSelectState {
    var editMode: EditMode = .inactive
    var selectedIDs: Set<Int> = []
    var hadNonEmptySelection = false
    var showDeleteConfirm = false
    var selectedDownloadedCount: Int = 0
    var selectedDownloadableCount: Int = 0
    var hasAnyUnreadSelected: Bool = false
    var hasAnyReadSelected: Bool = false

    @ObservationIgnored var onMarkRead: (() -> Void)?
    @ObservationIgnored var onMarkUnread: (() -> Void)?
    @ObservationIgnored var onDownloadSelected: (() -> Void)?
    @ObservationIgnored var onRequestDeleteLocal: (() -> Void)?

    var isActive: Bool { editMode == .active }
    var hasSelection: Bool { !selectedIDs.isEmpty }

    func finish() {
        selectedIDs.removeAll()
        hadNonEmptySelection = false
        showDeleteConfirm = false
        editMode = .inactive
    }

    func updateCapabilities(from stories: [Story]) {
        guard !selectedIDs.isEmpty else {
            selectedDownloadedCount = 0
            selectedDownloadableCount = 0
            hasAnyUnreadSelected = false
            hasAnyReadSelected = false
            return
        }
        let selected = stories.filter { selectedIDs.contains($0.id) }
        selectedDownloadedCount = selected.filter { $0.offlineStatus.isAvailableOffline }.count
        selectedDownloadableCount = selected.filter { !$0.offlineStatus.isAvailableOffline || $0.offlineStatus == .failed }.count
        hasAnyUnreadSelected = selected.contains { !$0.isRead }
        hasAnyReadSelected = selected.contains { $0.isRead }
    }
}

struct StoryFeedView: View {
    @Binding var selectedFeed: FeedType
    @Binding var selectedStory: Story?
    @Binding var searchText: String
    @Bindable var multiSelect: FeedMultiSelectState
    var isSplitSidebar: Bool = false

    @Environment(AppContainer.self) private var container
    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isStandardCompactPhone) private var isStandardCompactPhone
    @State private var stories: [Story] = []
    @State private var readingMinutesByStoryID: [Int: Int] = [:]
    @State private var searchTask: Task<Void, Never>?
    @State private var filterMode: FeedFilter = .all
    @State private var isRefreshing = false
    @State private var didAttemptOfflineRefresh = false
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
                StoryFeedHeaderBar(
                    selectedFeed: $selectedFeed,
                    filterMode: $filterMode,
                    isStandardCompactPhone: isStandardCompactPhone,
                    isSplitSidebar: isSplitSidebar,
                    namespace: filterPillNamespace,
                    reduceMotion: reduceMotion,
                    onRetapActive: { scrollToTop(using: scrollProxy) }
                )

                if !container.isOnline {
                    OfflineStatusBannerView(
                        isShowingOfflineFilter: filterMode == .offlineOnly,
                        didAttemptOfflineRefresh: didAttemptOfflineRefresh,
                        onSwitchToOffline: {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.85)) {
                                filterMode = .offlineOnly
                            }
                        }
                    )
                }

                if let syncProgress = container.activeSyncProgress, syncProgress.phase != .complete {
                    FlightPackProgressBannerView(
                        progress: syncProgress,
                        processingSymbolName: container.processingSymbolName,
                        onCancel: { container.cancelFlightPackDownload() }
                    )
                }

                List(selection: $multiSelect.selectedIDs) {
                    ForEach(displayedStories) { story in
                        storyRow(for: story)
                            .id(story.id)
                            .tag(story.id)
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
                .environment(\.editMode, $multiSelect.editMode)
                .contentMargins(.bottom, listBottomContentMargin, for: .scrollContent)
                .overlay(alignment: .bottom) {
                    if !isStandardCompactPhone && multiSelect.isActive {
                        FeedMultiSelectActionBar(multiSelect: multiSelect)
                            .padding(.horizontal, 12)
                            .padding(.bottom, audioReader.isPlayerVisible ? 164 : 10)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.88), value: multiSelect.isActive)
                .overlay {
                    if displayedStories.isEmpty && !isRefreshing {
                        StoryFeedEmptyStateView(
                            filterMode: filterMode,
                            searchText: searchText,
                            isOnline: container.isOnline,
                            hideReadStories: container.downloadSettings.hideReadStories,
                            onDownloadPack: { container.triggerFlightPackDownload() },
                            onShowReadStories: { container.downloadSettings.hideReadStories = false },
                            onClearSearch: { searchText = "" }
                        )
                    }
                }
                .refreshable { await refreshFromNetwork(animated: true) }
            }
            .onChange(of: selectedFeed) { _, _ in
                if multiSelect.isActive { multiSelect.finish() }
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
                ToolbarItem(placement: .topBarLeading) {
                    if multiSelect.isActive {
                        Text(multiSelect.selectedIDs.isEmpty ? "Select Posts" : "\(multiSelect.selectedIDs.count) Selected")
                            .font(.headline.monospacedDigit())
                    } else {
                        FeedTitleMenuButton(selectedFeed: $selectedFeed, showChevron: true)
                    }
                }
            } else if !isSplitSidebar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Feed", selection: $selectedFeed) { ForEach(FeedType.allCases) { Text($0.displayName).tag($0) } }
                    } label: { Label(selectedFeed.displayName, systemImage: "line.3.horizontal.decrease.circle") }
                }
            }
        }
        .alert("Delete Local Copies?", isPresented: $multiSelect.showDeleteConfirm) {
            Button("Delete Local Copies", role: .destructive) {
                Task { await performBatchDeleteLocal() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let count = multiSelect.selectedDownloadedCount
            Text("Remove offline files for \(count) \(count == 1 ? "post" : "posts")? Posts that aren't downloaded will be skipped.")
        }
        .onAppear { bindMultiSelectHandlers() }
        .onChange(of: multiSelect.selectedIDs) { _, newValue in
            if !newValue.isEmpty {
                multiSelect.hadNonEmptySelection = true
                multiSelect.updateCapabilities(from: displayedStories)
            } else if multiSelect.isActive && multiSelect.hadNonEmptySelection {
                multiSelect.finish()
            } else {
                multiSelect.updateCapabilities(from: displayedStories)
            }
        }
        .onChange(of: multiSelect.editMode) { _, newMode in
            if newMode != .active {
                multiSelect.selectedIDs.removeAll()
                multiSelect.hadNonEmptySelection = false
            }
            multiSelect.updateCapabilities(from: displayedStories)
        }
        .task(id: selectedFeed) {
            bindMultiSelectHandlers()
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
            if multiSelect.isActive { multiSelect.finish() }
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

    private var listBottomContentMargin: CGFloat {
        let audioOffset: CGFloat = audioReader.isPlayerVisible ? 156 : 0
        let multiSelectOffset: CGFloat = (!isStandardCompactPhone && multiSelect.isActive) ? 74 : 0
        return audioOffset + multiSelectOffset
    }

    private func storyRow(for story: Story) -> some View {
        rowButton(for: story)
            .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 14))
            .listRowSeparator(story.id == displayedStories.last?.id ? .hidden : .visible, edges: .bottom)
            .listRowBackground(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSplitSidebar && !multiSelect.isActive && selectedStory?.id == story.id
                        ? Color(.secondarySystemFill)
                        : Color.clear)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
            )
            .contextMenu { storyContextMenu(for: story) }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button { Task { await toggleReadState(story) } } label: {
                    Label(story.isRead ? "Unread" : "Read", systemImage: story.isRead ? "envelope.badge" : "envelope.open")
                }.tint(.blue)
                Button { container.enqueueForListening(story) } label: { Label("Queue Audio", systemImage: "headphones") }.tint(.indigo)
            }
            .swipeActions(edge: .leading) {
                Button { Task { await toggleBookmark(story) } } label: {
                    Label(story.isBookmarked ? "Unsave" : "Bookmark", systemImage: story.isBookmarked ? "bookmark.slash" : "bookmark")
                }.tint(.orange)
            }
            .accessibilityAction(named: "Save for Offline Reading") { Task { await container.archiveStoryImmediately(story) } }
            .accessibilityAction(named: story.isBookmarked ? "Remove Bookmark" : "Bookmark Post") { Task { await toggleBookmark(story) } }
            .accessibilityAction(named: "Listen") { container.startListening(to: story) }
    }

    @ViewBuilder
    private func rowButton(for story: Story) -> some View {
        let shouldForceRetry = story.offlineStatus == .failed || story.offlineStatus == .commentsOnlyPaywalled
        let openCommentsDirect = { container.navigateToStory(id: story.id, openComments: true) }
        let isEditing = multiSelect.isActive
        if isSplitSidebar {
            StoryRowView(
                story: story,
                readingMinutes: readingMinutesByStoryID[story.id],
                stageBox: container.stageAnimator.box(for: story.id),
                processingSymbolName: container.processingSymbolName,
                onQuickDownload: { Task { await container.archiveStoryImmediately(story, force: shouldForceRetry) } },
                onSelectStory: isEditing ? nil : { selectedStory = story },
                onSelectComments: (isEditing || story.isExternalLinkPost) ? nil : openCommentsDirect
            )
        } else {
            NavigationLink(value: story) {
                StoryRowView(
                    story: story,
                    readingMinutes: readingMinutesByStoryID[story.id],
                    stageBox: container.stageAnimator.box(for: story.id),
                    processingSymbolName: container.processingSymbolName,
                    onQuickDownload: { Task { await container.archiveStoryImmediately(story, force: shouldForceRetry) } },
                    onSelectComments: (isEditing || story.isExternalLinkPost) ? nil : openCommentsDirect
                )
            }
        }
    }

    @ViewBuilder
    private func storyContextMenu(for story: Story) -> some View {
        StoryRowContextMenuContent(
            story: story,
            onRedownload: {
                ReaderWebViewPool.shared.invalidate(for: story.id)
                Task { await container.archiveStoryImmediately(story, force: true) }
            },
            onToggleBookmark: { Task { await toggleBookmark(story) } },
            onListenNow: { container.startListening(to: story) },
            onQueueAudio: { container.enqueueForListening(story) },
            onShareURL: { sharePayload = ShareSheetPayload(items: [$0]) },
            onOpenURL: { openURL($0) },
            onMuteDomain: { muteDomain($0) }
        )
    }

    private func bindMultiSelectHandlers() {
        multiSelect.onMarkRead = { Task { await performBatchMarkRead(true) } }
        multiSelect.onMarkUnread = { Task { await performBatchMarkRead(false) } }
        multiSelect.onDownloadSelected = { performBatchDownload() }
        multiSelect.onRequestDeleteLocal = {
            if multiSelect.selectedDownloadedCount > 0 {
                multiSelect.showDeleteConfirm = true
            }
        }
    }

    private func performBatchMarkRead(_ isRead: Bool) async {
        let ids = Array(multiSelect.selectedIDs)
        guard !ids.isEmpty else { return }
        try? await container.repository.markStoriesRead(ids: ids, isRead: isRead)
        if !isRead {
            for id in ids { ReaderWebViewPool.shared.invalidate(for: id) }
        }
        container.recordReadChange(storyIDs: ids, isRead: isRead)
        multiSelect.finish()
        container.notifyLibraryChanged()
        container.scheduleAutoCloudSync()
    }

    private func performBatchDownload() {
        let ids = multiSelect.selectedIDs
        let targets = displayedStories.filter {
            ids.contains($0.id) && (!$0.offlineStatus.isAvailableOffline || $0.offlineStatus == .failed)
        }
        multiSelect.finish()
        for story in targets {
            let shouldForce = story.offlineStatus == .failed || story.offlineStatus == .commentsOnlyPaywalled
            container.ensureStoryDownloadStarted(story, force: shouldForce)
        }
    }

    private func performBatchDeleteLocal() async {
        let ids = Array(multiSelect.selectedIDs)
        guard !ids.isEmpty else { return }
        let removed = (try? await container.repository.deleteLocalArchives(forStoryIDs: ids, fileStore: container.fileStore)) ?? 0
        for id in ids {
            ReaderWebViewPool.shared.invalidate(for: id, includeLiveWeb: true)
        }
        multiSelect.finish()
        if removed > 0 {
            container.notifyLibraryChanged()
            container.scheduleWidgetReload()
        }
    }
}

/// Docked Liquid Glass floating action capsule displayed over the bottom search area on iPhone Duo / iPad
/// when 2-finger multi-select is active.
private struct FeedMultiSelectActionBar: View {
    @Bindable var multiSelect: FeedMultiSelectState

    var body: some View {
        HStack(spacing: 4) {
            Button {
                multiSelect.onMarkRead?()
            } label: {
                Image(systemName: "envelope.open")
                    .font(.system(size: 18, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: 38)
            }
            .disabled(!multiSelect.hasAnyUnreadSelected)
            .accessibilityLabel("Mark Read")

            Button {
                multiSelect.onMarkUnread?()
            } label: {
                Image(systemName: "envelope.badge")
                    .font(.system(size: 18, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: 38)
            }
            .disabled(!multiSelect.hasAnyReadSelected)
            .accessibilityLabel("Mark Unread")

            Button {
                multiSelect.onDownloadSelected?()
            } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(multiSelect.selectedDownloadableCount > 0 ? Color.orange : Color.secondary.opacity(0.45))
                    .frame(maxWidth: .infinity, minHeight: 38)
            }
            .disabled(multiSelect.selectedDownloadableCount == 0)
            .accessibilityLabel("Download Selected Posts")

            Button(role: .destructive) {
                multiSelect.onRequestDeleteLocal?()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(multiSelect.selectedDownloadedCount > 0 ? Color.red : Color.secondary.opacity(0.45))
                    .frame(maxWidth: .infinity, minHeight: 38)
            }
            .disabled(multiSelect.selectedDownloadedCount == 0)
            .accessibilityLabel("Delete Local Copies")

            Divider()
                .frame(height: 22)
                .padding(.horizontal, 2)

            Button {
                multiSelect.finish()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background(Color.primary.opacity(0.08), in: Circle())
            }
            .accessibilityLabel("Done selecting")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.24), radius: 14, y: 4)
    }
}

private extension StoryFeedView {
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
            container.recordDomainMuteChange(domain: clean, isMuted: true)
            container.notifyLibraryChanged()
            container.scheduleAutoCloudSync()
        }
    }

    func performSearch(query: String) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { Task { await reloadLocal(preserveOrder: false, animated: true) }; return }

        let currentFilter = filterMode
        searchTask = Task {
            let cutoff = currentFilter == .all ? container.downloadSettings.searchLookbackWindow.cutoffDate() : nil
            let offlineMatches = (try? await container.repository.searchOfflineStories(
                query: trimmed,
                since: cutoff,
                onlyOfflineReady: currentFilter == .offlineOnly,
                onlyBookmarked: currentFilter == .bookmarked
            )) ?? []
            guard !Task.isCancelled else { return }
            stories = offlineMatches
            await loadReadingMinutes(for: offlineMatches)
            guard currentFilter == .all else { return }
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
        if let updated = try? await container.repository.toggleBookmark(storyID: story.id) {
            container.recordBookmarkChange(storyIDs: [story.id], isBookmarked: updated)
        }
        container.scheduleAutoCloudSync()
        await reloadLocal(preserveOrder: filterMode == .all, animated: filterMode != .all)
    }

    func toggleReadState(_ story: Story) async {
        let next = !story.isRead
        try? await container.repository.markRead(storyID: story.id, isRead: next)
        if !next {
            ReaderWebViewPool.shared.invalidate(for: story.id)
        }
        container.recordReadChange(storyIDs: [story.id], isRead: next)
        container.scheduleAutoCloudSync()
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
            withAnimation(.easeInOut(duration: 0.22)) {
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
        guard container.isOnline else {
            didAttemptOfflineRefresh = true
            return
        }
        didAttemptOfflineRefresh = false
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let targetFeed = selectedFeed
        _ = try? await container.syncCoordinator.refreshFeed(targetFeed, limit: 30)
        hasMorePages = await container.syncCoordinator.hasMoreFeedPages(for: targetFeed, loadedCount: 30)
        await reloadLocal(preserveOrder: false, animated: animated)
    }
}
