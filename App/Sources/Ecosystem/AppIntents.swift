import AppIntents
import ArticleArchiver
import Foundation
import HNCore
import OfflineStorage
import WidgetKit

/// Enables users to attach an exact-time Apple Shortcuts Automation
/// (e.g., "Download HN Top 25 every morning at 7:00 AM on Wi-Fi").
struct PrefetchTopStoriesIntent: AppIntent {
    static let title: LocalizedStringResource = "Download Hacker News Offline Pack"
    static let description = IntentDescription("Downloads top Hacker News posts and comments for offline reading.")

    @Parameter(title: "Post Count", default: 25)
    var count: Int

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.example.threadbare"
        let appGroupID = "group.\(bundleID)"
        let baseDir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]

        let database = try DatabaseManager(databaseURL: baseDir.appendingPathComponent("threadbare.sqlite"))
        let fileStore = try ArchiveFileStore(baseDirectory: baseDir)
        let repo = StoryRepository(database: database)
        let coordinator = OfflineSyncCoordinator(
            firebase: FirebaseHNClient(),
            algolia: AlgoliaHNClient(),
            archiver: ArticleArchiver(fileStore: fileStore),
            repository: repo,
            fileStore: fileStore,
            database: database,
            onStoryArchived: { story, archive in
                try? await SpotlightIndexer.index(story: story, archive: archive)
            }
        )

        var settings: DownloadSettings
        if let data = UserDefaults.standard.data(forKey: "downloadSettings"),
           let decoded = try? JSONDecoder().decode(DownloadSettings.self, from: data) {
            settings = decoded
        } else {
            settings = DownloadSettings()
        }
        settings.storiesPerSync = max(5, min(count, 100))

        let downloaded = try await coordinator.syncTopStories(
            settings: settings,
            downloadOnly: true,
            refreshFeedsFirst: true
        )
        WidgetCenter.shared.reloadAllTimelines()
        return .result(dialog: "Downloaded \(downloaded) Hacker News posts for offline reading.")
    }
}

struct ThreadbareShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: PrefetchTopStoriesIntent(),
            phrases: [
                "Download Hacker News in \(.applicationName)",
                "Prefetch \(.applicationName) posts"
            ],
            shortTitle: "Download HN Pack",
            systemImageName: "airplane.circle"
        )
    }
}
