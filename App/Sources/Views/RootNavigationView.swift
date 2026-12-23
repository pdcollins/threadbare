import HNCore
import SwiftUI

/// Adaptive root layout built for standard iPhones AND iPhone Duo:
/// - Folded (5.4" outer display): Compact NavigationStack with trailing vertical toolbar.
/// - Unfolded (7.6" inner display): Two-column NavigationSplitView (Feed + Book-Pose Detail).
struct RootNavigationView: View {
    @Binding var selectedStory: Story?
    @Environment(AppContainer.self) private var container
    @State private var selectedFeed: FeedType = .top
    @State private var showSettings = false

    var body: some View {
        NavigationSplitView {
            StoryFeedView(selectedFeed: $selectedFeed, selectedStory: $selectedStory)
                .toolbar {
                    primaryFeedToolbar
                }
        } detail: {
            if let story = selectedStory {
                DuoStoryDetailView(story: story)
            } else {
                ContentUnavailableView(
                    "Select a Story",
                    systemImage: "newspaper",
                    description: Text("Choose a Hacker News story to read offline or explore its discussion.")
                )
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
    /// Shows a smooth circular progress ring around the download arrow while downloading/processing.
    private var bulkDownloadMenuButton: some View {
        Menu {
            ForEach([10, 20, 30, 50], id: \.self) { count in
                Button {
                    container.triggerFlightPackDownload(count: count)
                } label: {
                    Label("Download Top \(count)", systemImage: "arrow.down.circle")
                }
            }
        } label: {
            if let progress = container.activeSyncProgress {
                let fraction = Double(progress.completed) / Double(max(1, progress.total))
                let isProcessing = progress.phase == .processing
                CircularDownloadProgressIcon(
                    progress: max(0.08, fraction),
                    symbolName: isProcessing ? "sparkles" : "arrow.down",
                    tint: isProcessing ? .blue : .orange,
                    size: 22
                )
                .accessibilityLabel("\(progress.phase.label) \(progress.completed) of \(progress.total)")
            } else {
                Label(
                    "Download Top \(container.downloadSettings.storiesPerSync)",
                    systemImage: "arrow.down.circle"
                )
            }
        } primaryAction: {
            container.triggerFlightPackDownload()
        }
        .disabled(container.activeSyncProgress != nil)
    }
}
