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
    @State private var compactPath: [Story] = []
    @State private var isShowingComments = false
    @State private var showSettings = false

    var body: some View {
        Group {
            if horizontalSizeClass == .compact {
                NavigationStack(path: $compactPath) {
                    StoryFeedView(selectedFeed: $selectedFeed, selectedStory: $selectedStory, isSplitSidebar: false)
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
                    StoryFeedView(selectedFeed: $selectedFeed, selectedStory: $selectedStory, isSplitSidebar: true)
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
                            "Select a Story",
                            systemImage: "newspaper",
                            description: Text("Choose a Hacker News story to read offline or explore its discussion.")
                        )
                    }
                }
            }
        }
        .onChange(of: compactPath) { _, newPath in
            if horizontalSizeClass == .compact {
                selectedStory = newPath.last
            }
        }
        .onChange(of: selectedStory) { _, newStory in
            if newStory == nil {
                ReaderWebViewPool.shared.activeVisibleStoryID = nil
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
            }
        }
    }

    @ToolbarContentBuilder
    private var primaryFeedToolbar: some ToolbarContent {
        if #available(iOS 27.0, *) {
            ToolbarItemGroup(placement: .primaryAction) {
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
            .visibilityPriority(.high)
        } else {
            ToolbarItemGroup(placement: .primaryAction) {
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
        }
    }

    private var settingsButton: some View {
        Button { showSettings = true } label: {
            Label("Settings", systemImage: "gearshape")
        }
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
    }
}

/// Isolated toolbar button observing ONLY `bulkBox` so bulk progress animation never re-renders `RootNavigationView`.
private struct BulkDownloadToolbarButton: View {
    let bulkBox: StoryStageBox
    let defaultCount: Int
    let processingSymbolName: String
    let onDownload: (Int?) -> Void
    let onCancel: () -> Void

    private var iconTransitionKey: Int {
        if let stage = bulkBox.stage {
            switch stage {
            case .downloading: return 2
            case .downloadedPendingProcessing: return 3
            case .processing: return 4
            }
        }
        switch bulkBox.bulkFeedback {
        case .idle: return 0
        case .checking: return 1
        case .upToDate: return 5
        }
    }

    var body: some View {
        ZStack {
            if let stage = bulkBox.stage {
                Menu {
                    Button(role: .destructive, action: onCancel) {
                        Label("Cancel Download", systemImage: "xmark.circle")
                    }
                } label: {
                    bulkStageIcon(stage)
                }
                .transition(.scale(scale: 0.55).combined(with: .opacity))
            } else if case let .checking(progress) = bulkBox.bulkFeedback {
                CircularDownloadProgressIcon(progress: progress, symbolName: "arrow.down", tint: .orange, size: 22)
                    .transition(.scale(scale: 0.55).combined(with: .opacity))
                    .accessibilityLabel("Checking offline articles")
            } else if bulkBox.bulkFeedback == .upToDate {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.green)
                    .transition(.scale(scale: 0.55).combined(with: .opacity))
                    .accessibilityLabel("Articles already saved offline")
            } else {
                Menu {
                    ForEach([10, 20, 30, 50], id: \.self) { count in
                        Button { onDownload(count) } label: {
                            Label("Download \(count) Articles", systemImage: "arrow.down.circle")
                        }
                    }
                } label: {
                    Label("Download \(defaultCount) Articles", systemImage: "arrow.down.circle")
                } primaryAction: {
                    onDownload(nil)
                }
                .transition(.scale(scale: 0.55).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.78), value: iconTransitionKey)
    }

    @ViewBuilder
    private func bulkStageIcon(_ stage: StorySyncStage) -> some View {
        switch stage {
        case let .downloading(progress):
            CircularDownloadProgressIcon(progress: progress, symbolName: "arrow.down", tint: .orange, size: 22)
                .accessibilityLabel("Downloading articles")
        case .downloadedPendingProcessing:
            Image(systemName: processingSymbolName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.blue)
                .accessibilityLabel("Downloaded, preparing to process")
        case let .processing(progress):
            CircularDownloadProgressIcon(progress: progress, symbolName: processingSymbolName, tint: .blue, size: 22)
                .accessibilityLabel("Processing articles offline")
        }
    }
}
