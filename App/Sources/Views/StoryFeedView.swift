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
    @Bindable var multiSelect: FeedMultiSelectState
    var isSplitSidebar: Bool = false

    @Environment(AppContainer.self) var container
    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.isStandardCompactPhone) private var isStandardCompactPhone
    @State var stories: [Story] = []
    @State var readingMinutesByStoryID: [Int: Int] = [:]
    @State var searchTask: Task<Void, Never>?
    @State private var feedSwitchScrollTask: Task<Void, Never>?
    @State var filterMode: FeedFilter = .all
    @State var isRefreshing = false
    @State var didAttemptOfflineRefresh = false
    @State var isLoadingMore = false
    @State var hasMorePages = true
    @State private var sharePayload: ShareSheetPayload?
    @Namespace private var filterPillNamespace

    var displayedStories: [Story] {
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
                    if filterMode == .all && searchText.trimmingCharacters(in: .whitespaces).isEmpty && container.isOnline && !container.isQAFixtureMode && hasMorePages && !displayedStories.isEmpty {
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
                .accessibilityIdentifier("qa.feed.list")
                .environment(\.editMode, $multiSelect.editMode)
                .contentMargins(.bottom, listBottomContentMargin, for: .scrollContent)
                .overlay(alignment: .bottom) {
                    if !isStandardCompactPhone && multiSelect.isActive {
                        FeedMultiSelectActionBar(multiSelect: multiSelect)
                            .padding(.horizontal, 12)
                            .padding(.bottom, audioReader.isPlayerVisible ? 190 : 10)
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
            .onChange(of: selectedFeed) { _, newFeed in
                if multiSelect.isActive { multiSelect.finish() }
                feedSwitchScrollTask?.cancel()
                feedSwitchScrollTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(60))
                    guard !Task.isCancelled, selectedFeed == newFeed else { return }
                    scrollToTop(using: scrollProxy)
                }
            }
            .onDisappear { feedSwitchScrollTask?.cancel() }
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
        let audioOffset: CGFloat = audioReader.isPlayerVisible ? 184 : 0
        let multiSelectOffset: CGFloat = (!isStandardCompactPhone && multiSelect.isActive) ? 74 : 0
        return audioOffset + multiSelectOffset
    }
}

private extension StoryFeedView {
    func storyRow(for story: Story) -> some View {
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
            .accessibilityAction(named: "Open Comments") {
                if !story.isExternalLinkPost { container.navigateToStory(id: story.id, openComments: true) }
            }
            .accessibilityAction(named: "Save for Offline Reading") { Task { await container.archiveStoryImmediately(story) } }
            .accessibilityAction(named: story.isBookmarked ? "Remove Bookmark" : "Bookmark Post") { Task { await toggleBookmark(story) } }
            .accessibilityAction(named: "Listen") { container.startListening(to: story) }
    }

    @ViewBuilder
    func rowButton(for story: Story) -> some View {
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
    func storyContextMenu(for story: Story) -> some View {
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

    func bindMultiSelectHandlers() {
        multiSelect.onMarkRead = { Task { await performBatchMarkRead(true) } }
        multiSelect.onMarkUnread = { Task { await performBatchMarkRead(false) } }
        multiSelect.onDownloadSelected = { performBatchDownload() }
        multiSelect.onRequestDeleteLocal = {
            if multiSelect.selectedDownloadedCount > 0 {
                multiSelect.showDeleteConfirm = true
            }
        }
    }
}
