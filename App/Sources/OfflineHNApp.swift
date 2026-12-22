import ArticleArchiver
import AudioReader
import HNCore
import OfflineStorage
import SwiftUI

@main
struct OfflineHNApp: App {
    @State private var audioReader = AudioReaderController()
    @State private var selectedStory: Story?

    var body: some Scene {
        WindowGroup {
            RootNavigationView(selectedStory: $selectedStory)
                .environment(audioReader)
                .onContinueUserActivity("\(Bundle.main.bundleIdentifier ?? "com.example.offlinehn").viewStory") { activity in
                    if let storyID = activity.userInfo?["storyID"] as? Int {
                        // Deep-link Handoff / CoreSpotlight story selection
                        NotificationCenter.default.post(name: .openStoryByID, object: storyID)
                    }
                }
        }
    }
}

extension Notification.Name {
    static let openStoryByID = Notification.Name("OfflineHN.openStoryByID")
}
