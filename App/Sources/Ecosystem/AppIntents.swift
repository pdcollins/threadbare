import AppIntents
import Foundation

/// Enables users to attach an exact-time Apple Shortcuts Automation
/// (e.g., "Download HN Top 25 every morning at 7:00 AM on Wi-Fi").
struct PrefetchTopStoriesIntent: AppIntent {
    static let title: LocalizedStringResource = "Download Hacker News Offline Pack"
    static let description = IntentDescription("Downloads top Hacker News stories and comments for offline reading.")

    @Parameter(title: "Story Count", default: 25)
    var count: Int

    func perform() async throws -> some IntentResult & ProvidesDialog {
        // Wire to ArticleArchiver + DatabaseManager
        return .result(dialog: "Started archiving the top \(count) Hacker News stories for offline reading.")
    }
}

struct OfflineHNShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: PrefetchTopStoriesIntent(),
            phrases: [
                "Download Hacker News in \(.applicationName)",
                "Prefetch \(.applicationName) stories"
            ],
            shortTitle: "Download HN Pack",
            systemImageName: "airplane.circle"
        )
    }
}
