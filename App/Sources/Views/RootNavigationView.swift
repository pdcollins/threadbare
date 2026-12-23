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

    private var iconMode: Int {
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

    private var isIdle: Bool { bulkBox.stage == nil && bulkBox.bulkFeedback == .idle }

    var body: some View {
        // Keep ONE permanent outer Menu in the Liquid Glass toolbar so swapping states NEVER
        // tears down the bar button item or detaches the icon to the center of the app frame.
        Menu {
            if bulkBox.stage != nil {
                Button(role: .destructive, action: onCancel) {
                    Label("Cancel Download", systemImage: "xmark.circle")
                }
            } else if case .checking = bulkBox.bulkFeedback {
                Text("Checking Offline Articles...")
            } else if bulkBox.bulkFeedback == .upToDate {
                Text("All Articles Saved Offline")
            } else {
                ForEach([10, 20, 30, 50], id: \.self) { count in
                    Button { onDownload(count) } label: {
                        Label("Download \(count) Articles", systemImage: "arrow.down.circle")
                    }
                }
            }
        } label: {
            iconLabel
        } primaryAction: {
            if isIdle {
                onDownload(nil)
            }
        }
    }

    private var iconLabel: some View {
        let activeProgress: Double = {
            if case let .downloading(prog) = bulkBox.stage { return prog }
            if case let .checking(prog) = bulkBox.bulkFeedback { return prog }
            return 0.04
        }()
        let procProgress: Double = {
            if case let .processing(prog) = bulkBox.stage { return prog }
            return 0.04
        }()

        return ZStack {
            Image(systemName: "arrow.down.circle")
                .opacity(iconMode == 0 ? 1 : 0)
                .scaleEffect(iconMode == 0 ? 1 : 0.45)

            CircularDownloadProgressIcon(progress: activeProgress, symbolName: "arrow.down", tint: .orange, size: 22)
                .opacity(iconMode == 1 || iconMode == 2 ? 1 : 0)
                .scaleEffect(iconMode == 1 || iconMode == 2 ? 1 : 0.45)

            Image(systemName: processingSymbolName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.blue)
                .opacity(iconMode == 3 ? 1 : 0)
                .scaleEffect(iconMode == 3 ? 1 : 0.45)

            CircularDownloadProgressIcon(progress: procProgress, symbolName: processingSymbolName, tint: .blue, size: 22)
                .opacity(iconMode == 4 ? 1 : 0)
                .scaleEffect(iconMode == 4 ? 1 : 0.45)

            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.green)
                .opacity(iconMode == 5 ? 1 : 0)
                .scaleEffect(iconMode == 5 ? 1 : 0.45)
        }
        .frame(width: 24, height: 24)
        .animation(.spring(response: 0.30, dampingFraction: 0.78), value: iconMode)
        .accessibilityLabel(accessibilityLabelText)
    }

    private var accessibilityLabelText: String {
        switch iconMode {
        case 1: "Checking offline articles"
        case 2: "Downloading articles"
        case 3: "Downloaded, preparing to process"
        case 4: "Processing articles offline"
        case 5: "Articles already saved offline"
        default: "Download \(defaultCount) Articles"
        }
    }
}
