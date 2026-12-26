import ArticleArchiver
import AudioReader
import HNCore
import SwiftUI

/// Adaptive root layout built for standard iPhones AND iPhone Duo:
/// - Folded (5.4" outer display / compact width): Native `NavigationStack` with `.navigationDestination`
///   so pushing an article never suffers `NavigationSplitView`'s collapsed-detail header pop-in.
/// - Unfolded (7.6" inner display / regular width): Two-column `NavigationSplitView` (Feed + Detail).
struct RootNavigationView: View {
    @Binding var selectedStory: Story?
    @Environment(AppContainer.self) private var container
    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var selectedFeed: FeedType = .top
    @State private var searchText: String = ""
    @State private var compactPath: [Story] = []
    @State private var isShowingComments = false
    @State private var showSettings = false
    @State private var hasSystemVerticalBar = VerticalBarEdgeObserver.initialHasVerticalBar()
    @State private var feedMultiSelect = FeedMultiSelectState()

    private var isStandardCompactPhone: Bool {
        horizontalSizeClass == .compact && !hasSystemVerticalBar
    }

    var body: some View {
        Group {
            if horizontalSizeClass == .compact {
                NavigationStack(path: $compactPath) {
                    StoryFeedView(selectedFeed: $selectedFeed, selectedStory: $selectedStory, searchText: $searchText, multiSelect: feedMultiSelect, isSplitSidebar: false)
                        .toolbar { primaryFeedToolbar }
                        .navigationDestination(for: Story.self) { story in
                            DuoStoryDetailView(
                                story: story,
                                isShowingComments: $isShowingComments,
                                expectedSizeClass: .compact
                            )
                        }
                }
            } else {
                NavigationSplitView {
                    StoryFeedView(selectedFeed: $selectedFeed, selectedStory: $selectedStory, searchText: $searchText, multiSelect: feedMultiSelect, isSplitSidebar: true)
                        .toolbar { primaryFeedToolbar }
                } detail: {
                    if let story = selectedStory {
                        DuoStoryDetailView(
                            story: story,
                            isShowingComments: $isShowingComments,
                            expectedSizeClass: .regular
                        )
                    } else {
                        ContentUnavailableView(
                            "Select a Post",
                            systemImage: "newspaper",
                            description: Text("Choose a Hacker News post to read offline or explore its discussion.")
                        )
                        .accessibilityIdentifier("qa.detail.emptyPlaceholder")
                    }
                }
            }
        }
        .environment(\.isStandardCompactPhone, isStandardCompactPhone)
        .background {
            VerticalBarEdgeObserver(hasVerticalBar: $hasSystemVerticalBar)
                .frame(width: 0, height: 0)
        }
        .onChange(of: compactPath) { _, newPath in
            if horizontalSizeClass == .compact {
                selectedStory = newPath.last
            }
        }
        .onChange(of: selectedStory) { _, newStory in
            if newStory == nil {
                ReaderWebViewPool.shared.activeVisibleRenderKey = nil
                isShowingComments = false
            }
            guard horizontalSizeClass == .compact else { return }
            if let newStory {
                if compactPath.last != newStory {
                    compactPath = [newStory]
                }
            } else if !compactPath.isEmpty {
                compactPath = []
            }
        }
        .onChange(of: horizontalSizeClass) { _, newClass in
            if newClass == .compact, let story = selectedStory, compactPath.last != story {
                compactPath = [story]
            }
        }
        .onChange(of: container.pendingNavigationTarget) { _, target in
            guard let target else { return }
            handleNavigationTarget(target)
        }
        .overlay(alignment: .bottom) {
            AudioMiniPlayerBar()
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
    }

    private func handleNavigationTarget(_ target: StoryNavigationTarget) {
        if let current = selectedStory, current.id == target.storyID {
            if horizontalSizeClass == .compact && compactPath.last != current {
                compactPath = [current]
            }
            return
        }
        // Check in-memory feed caches synchronously first for instant navigation
        for feedStories in container.cachedFeedStories.values {
            if let match = feedStories.first(where: { $0.id == target.storyID }) {
                selectedStory = match
                if horizontalSizeClass == .compact {
                    compactPath = [match]
                }
                return
            }
        }
        Task {
            if let cached = try? await container.repository.fetchStory(id: target.storyID) {
                selectedStory = cached
                if horizontalSizeClass == .compact {
                    compactPath = [cached]
                }
            } else if let resolved = try? await container.firebase.fetchStoryResolvingComment(id: target.storyID) {
                try? await container.repository.ensureStoryExists(resolved.story)
                if let commentID = resolved.linkedCommentID {
                    container.pendingNavigationTarget = StoryNavigationTarget(
                        storyID: resolved.story.id,
                        openComments: true,
                        targetCommentID: commentID
                    )
                }
                selectedStory = resolved.story
                if horizontalSizeClass == .compact {
                    compactPath = [resolved.story]
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var primaryFeedToolbar: some ToolbarContent {
        if isStandardCompactPhone {
            ToolbarItem(placement: .topBarTrailing) {
                if feedMultiSelect.isActive {
                    Button("Done") { feedMultiSelect.finish() }
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("qa.multiselect.done")
                } else {
                    settingsButton
                }
            }
            if feedMultiSelect.isActive {
                ToolbarItemGroup(placement: .bottomBar) {
                    Button { feedMultiSelect.onMarkRead?() } label: {
                        Label("Mark Read", systemImage: "envelope.open")
                    }
                    .disabled(!feedMultiSelect.hasAnyUnreadSelected)
                    .accessibilityIdentifier("qa.multiselect.markRead")
                    Spacer()
                    Button { feedMultiSelect.onMarkUnread?() } label: {
                        Label("Mark Unread", systemImage: "envelope.badge")
                    }
                    .disabled(!feedMultiSelect.hasAnyReadSelected)
                    .accessibilityIdentifier("qa.multiselect.markUnread")
                    Spacer()
                    Button { feedMultiSelect.onDownloadSelected?() } label: {
                        Label("Download Selected", systemImage: "arrow.down.circle")
                            .foregroundStyle(feedMultiSelect.selectedDownloadableCount > 0 ? Color.orange : Color.secondary)
                    }
                    .disabled(feedMultiSelect.selectedDownloadableCount == 0)
                    .accessibilityIdentifier("qa.multiselect.download")
                    Spacer()
                    Button(role: .destructive) { feedMultiSelect.onRequestDeleteLocal?() } label: {
                        Label("Delete Local Copies", systemImage: "trash")
                            .foregroundStyle(feedMultiSelect.selectedDownloadedCount > 0 ? Color.red : Color.secondary)
                    }
                    .disabled(feedMultiSelect.selectedDownloadedCount == 0)
                    .accessibilityIdentifier("qa.multiselect.delete")
                }
            } else {
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItemGroup(placement: .bottomBar) {
                    audioPlaybackToggleButton
                    BulkDownloadToolbarButton(
                        bulkBox: container.stageAnimator.bulkBox,
                        defaultCount: container.downloadSettings.storiesPerSync,
                        processingSymbolName: container.processingSymbolName,
                        onDownload: { container.triggerFlightPackDownload(count: $0) },
                        onCancel: { container.cancelFlightPackDownload() }
                    )
                }
            }
        } else {
            #if compiler(>=6.4)
            if #available(iOS 27.0, *) {
                ToolbarItemGroup(placement: .primaryAction) { duoFeedActionButtons }
                    .visibilityPriority(.high)
            } else {
                ToolbarItemGroup(placement: .primaryAction) { duoFeedActionButtons }
            }
            #else
            ToolbarItemGroup(placement: .primaryAction) { duoFeedActionButtons }
            #endif
        }
    }

    @ViewBuilder
    private var duoFeedActionButtons: some View {
        settingsButton
        audioPlaybackToggleButton
        BulkDownloadToolbarButton(
            bulkBox: container.stageAnimator.bulkBox,
            defaultCount: container.downloadSettings.storiesPerSync,
            processingSymbolName: container.processingSymbolName,
            onDownload: { container.triggerFlightPackDownload(count: $0) },
            onCancel: { container.cancelFlightPackDownload() }
        )
    }

    private var settingsButton: some View {
        Button { showSettings = true } label: {
            Label("Settings", systemImage: "gearshape")
        }
        .accessibilityIdentifier("qa.toolbar.settings")
    }

    private var audioPlaybackToggleButton: some View {
        Button {
            audioReader.togglePlayerVisibility()
        } label: {
            Image(systemName: audioReader.isPlaying ? "waveform" : "headphones")
                .foregroundStyle(audioReader.isPlaying ? .orange : (audioReader.hasLoadedContent ? .primary : .secondary))
        }
        .disabled(!audioReader.hasLoadedContent)
        .accessibilityLabel(audioReader.isPlayerVisible ? "Hide audio player" : "Show audio player")
        .accessibilityIdentifier("qa.toolbar.audio")
    }
}

/// Isolated toolbar button observing ONLY `bulkBox` so bulk progress animation never re-renders `RootNavigationView`.
/// Uses a pure native `Image(systemName:)` label inside ONE permanent `Menu` so iOS 27's Liquid Glass
/// side toolbar keeps it anchored inside the side rail pill across every state (idle, checking, downloading,
/// processing, and up-to-date) without ever detaching to the top bar.
private struct BulkDownloadToolbarButton: View {
    let bulkBox: StoryStageBox
    let defaultCount: Int
    let processingSymbolName: String
    let onDownload: (Int?) -> Void
    let onCancel: () -> Void

    private var symbolName: String {
        if let stage = bulkBox.stage {
            switch stage {
            case .downloading: return "arrow.down.circle.fill"
            case .downloadedPendingProcessing, .processing: return processingSymbolName
            }
        }
        switch bulkBox.bulkFeedback {
        case .idle: return "arrow.down.circle"
        case .checking: return "arrow.down.circle.fill"
        case .upToDate: return "checkmark.circle.fill"
        }
    }

    private var symbolTint: Color {
        if let stage = bulkBox.stage {
            switch stage {
            case .downloading: return .orange
            case .downloadedPendingProcessing, .processing: return .blue
            }
        }
        switch bulkBox.bulkFeedback {
        case .idle: return .primary
        case .checking: return .orange
        case .upToDate: return .green
        }
    }

    private var isActiveMotion: Bool {
        if bulkBox.stage != nil { return true }
        if case .checking = bulkBox.bulkFeedback { return true }
        return false
    }

    private var isIdle: Bool { bulkBox.stage == nil && bulkBox.bulkFeedback == .idle }

    var body: some View {
        Menu {
            if isActiveMotion {
                Button(role: .destructive, action: onCancel) {
                    Label("Cancel Download", systemImage: "xmark.circle")
                }
            } else if bulkBox.bulkFeedback == .upToDate {
                Text("All Posts Saved Offline")
            } else {
                ForEach([10, 20, 30, 50], id: \.self) { count in
                    Button { onDownload(count) } label: {
                        Label("Download \(count) Posts", systemImage: "arrow.down.circle")
                    }
                }
            }
        } label: {
            Image(systemName: symbolName)
                .foregroundStyle(symbolTint)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.pulse, isActive: isActiveMotion)
                .accessibilityLabel(accessibilityLabelText)
        } primaryAction: {
            if isIdle {
                onDownload(nil)
            }
        }
        .accessibilityIdentifier("qa.toolbar.bulkDownload")
    }

    private var accessibilityLabelText: String {
        if let stage = bulkBox.stage {
            switch stage {
            case .downloading: return "Downloading posts"
            case .downloadedPendingProcessing: return "Downloaded, preparing to process"
            case .processing: return "Processing posts offline"
            }
        }
        switch bulkBox.bulkFeedback {
        case .checking: return "Checking offline posts"
        case .upToDate: return "Posts already saved offline"
        case .idle: return "Download \(defaultCount) Posts"
        }
    }
}
