import ArticleArchiver
import HNCore
import SwiftUI

/// Adaptive root layout built for standard iPhones AND iPhone Duo:
/// - Folded (5.4" outer display / compact width): Native `NavigationStack` with `.navigationDestination`
///   so pushing an article never suffers `NavigationSplitView`'s collapsed-detail header pop-in.
/// - Unfolded (7.6" inner display / regular width): Two-column `NavigationSplitView` (Feed + Detail).
struct RootNavigationView: View {
    @Binding var selectedStory: Story?
    @Environment(AppContainer.self) private var container
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var selectedFeed: FeedType = .top
    @State private var compactPath: [Story] = []
    @State private var showSettings = false

    var body: some View {
        Group {
            if horizontalSizeClass == .compact {
                NavigationStack(path: $compactPath) {
                    StoryFeedView(selectedFeed: $selectedFeed, selectedStory: $selectedStory, isSplitSidebar: false)
                        .toolbar { primaryFeedToolbar }
                        .navigationDestination(for: Story.self) { story in
                            DuoStoryDetailView(story: story)
                        }
                }
            } else {
                NavigationSplitView {
                    StoryFeedView(selectedFeed: $selectedFeed, selectedStory: $selectedStory, isSplitSidebar: true)
                        .toolbar { primaryFeedToolbar }
                } detail: {
                    if let story = selectedStory {
                        DuoStoryDetailView(story: story)
                            .id(story.id)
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
        .safeAreaInset(edge: .bottom) {
            AudioMiniPlayerBar()
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
    }

    @ToolbarContentBuilder
    private var primaryFeedToolbar: some ToolbarContent {
        if #available(iOS 27.0, *) {
            ToolbarItemGroup(placement: .primaryAction) {
                settingsButton
                bulkDownloadMenuButton
            }
            .visibilityPriority(.high)
        } else {
            ToolbarItemGroup(placement: .primaryAction) {
                settingsButton
                bulkDownloadMenuButton
            }
        }
    }

    private var settingsButton: some View {
        Button { showSettings = true } label: {
            Label("Settings", systemImage: "gearshape")
        }
    }

    /// Single tap downloads uncached stories in the user's Top N; long-press lets the user pick Top 10 / 20 / 30 / 50.
    /// While a bulk download/processing job is active, tapping the ring offers Cancel Download.
    @ViewBuilder
    private var bulkDownloadMenuButton: some View {
        if let stage = container.bulkSyncStage {
            Menu {
                Button(role: .destructive) {
                    container.cancelFlightPackDownload()
                } label: {
                    Label("Cancel Download", systemImage: "xmark.circle")
                }
            } label: {
                bulkStageIcon(stage)
            }
        } else {
            Menu {
                ForEach([10, 20, 30, 50], id: \.self) { count in
                    Button {
                        container.triggerFlightPackDownload(count: count)
                    } label: {
                        Label("Download Top \(count)", systemImage: "arrow.down.circle")
                    }
                }
            } label: {
                Label(
                    "Download Top \(container.downloadSettings.storiesPerSync)",
                    systemImage: "arrow.down.circle"
                )
            } primaryAction: {
                container.triggerFlightPackDownload()
            }
        }
    }

    @ViewBuilder
    private func bulkStageIcon(_ stage: StorySyncStage) -> some View {
        switch stage {
        case let .downloading(progress):
            CircularDownloadProgressIcon(progress: progress, symbolName: "arrow.down", tint: .orange, size: 22)
                .accessibilityLabel("Downloading articles")
        case .downloadedPendingProcessing:
            Image(systemName: "sparkles")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.blue)
                .accessibilityLabel("Downloaded, preparing to process")
        case let .processing(progress):
            CircularDownloadProgressIcon(progress: progress, symbolName: "sparkles", tint: .blue, size: 22)
                .accessibilityLabel("Processing articles offline")
        }
    }
}
