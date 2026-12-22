import HNCore
import SwiftUI

/// Adaptive root layout built for standard iPhones AND iPhone Duo:
/// - Folded (5.4" outer display): Compact NavigationStack with trailing vertical toolbar.
/// - Unfolded (7.6" inner display): Two-column NavigationSplitView (Feed + Book-Pose Detail).
struct RootNavigationView: View {
    @Binding var selectedStory: Story?
    @State private var selectedFeed: FeedType = .top
    @State private var showSettings = false
    @State private var showHighlights = false

    var body: some View {
        NavigationSplitView {
            StoryFeedView(selectedFeed: $selectedFeed, selectedStory: $selectedStory)
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button { showHighlights = true } label: {
                            Label("Highlights", systemImage: "highlighter")
                        }
                        Button { showSettings = true } label: {
                            Label("Settings", systemImage: "gearshape")
                        }
                    }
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
        .sheet(isPresented: $showHighlights) {
            NavigationStack {
                HighlightsListView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showHighlights = false }
                        }
                    }
            }
        }
    }
}
