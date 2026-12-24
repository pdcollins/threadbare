import ArticleArchiver
import AudioReader
import BackgroundTasks
import CoreSpotlight
import HNCore
import OfflineStorage
import SwiftUI

@main
struct ThreadbareApp: App {
    @State private var container = AppContainer()
    @State private var selectedStory: Story?
    @Environment(\.scenePhase) private var scenePhase

    private var handoffActivityType: String {
        "\(Bundle.main.bundleIdentifier ?? "com.example.threadbare").viewStory"
    }

    var body: some Scene {
        WindowGroup {
            RootNavigationView(selectedStory: $selectedStory)
                .environment(container)
                .environment(container.audioReader)
                .onAppear {
                    registerBackgroundTasks()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        container.audioReader.persistSessionState()
                        container.scheduleBackgroundTasksAsync()
                    } else if phase == .active {
                        Task.detached(priority: .userInitiated) {
                            try? await Task.sleep(for: .milliseconds(400))
                            await processShareExtensionQueue()
                            await container.resumePendingOfflineProcessing()
                        }
                        Task.detached(priority: .background) {
                            // Let initial feed render and user scrolling settle before automatic cloud sync.
                            try? await Task.sleep(for: .seconds(4.0))
                            await container.scheduleAutoCloudSync(delaySeconds: 0.5)
                        }
                    }
                }
                .onContinueUserActivity(handoffActivityType) { activity in
                    if let storyID = activity.userInfo?["storyID"] as? Int {
                        openStory(id: storyID)
                    }
                }
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    if let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                       identifier.hasPrefix("hn-story-"),
                       let storyID = Int(identifier.replacingOccurrences(of: "hn-story-", with: "")) {
                        openStory(id: storyID)
                    }
                }
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    if let webURL = activity.webpageURL,
                       let storyID = URLSanitizer.extractHackerNewsItemID(from: webURL) {
                        openStory(id: storyID)
                    }
                }
                .onOpenURL { url in
                    // Deep links from widgets or HN links: threadbare://story/<id> or news.ycombinator.com/item?id=<id>
                    if let storyID = URLSanitizer.extractHackerNewsItemID(from: url) {
                        openStory(id: storyID)
                    }
                }
        }
    }

    private func openStory(id: Int) {
        Task {
            if let cached = try? await container.repository.fetchStory(id: id) {
                selectedStory = cached
            } else if let resolved = try? await container.firebase.fetchStoryResolvingComment(id: id) {
                try? await container.repository.ensureStoryExists(resolved.story)
                if let commentID = resolved.linkedCommentID {
                    container.navigateToStory(id: resolved.story.id, openComments: true, targetCommentID: commentID)
                }
                selectedStory = resolved.story
            }
        }
    }

    private func registerBackgroundTasks() {
        let syncCoordinator = container.syncCoordinator
        let bgSync = container.backgroundSync
        let containerRef = container

        bgSync.registerTasks(
            onRefresh: { task in
                nonisolated(unsafe) let refreshTask = task
                let operation = Task {
                    let currentSettings = await containerRef.downloadSettings
                    _ = try? await syncCoordinator.refreshFeed(.top, limit: 30)
                    bgSync.scheduleBackgroundTasks(settings: currentSettings)
                    refreshTask.setTaskCompleted(success: true)
                }
                refreshTask.expirationHandler = {
                    operation.cancel()
                    refreshTask.setTaskCompleted(success: false)
                }
            },
            onArchive: { task in
                nonisolated(unsafe) let processingTask = task
                let operation = Task {
                    let currentSettings = await containerRef.downloadSettings
                    await containerRef.runBackgroundArchiveSync()
                    bgSync.scheduleBackgroundTasks(settings: currentSettings)
                    processingTask.setTaskCompleted(success: true)
                }
                processingTask.expirationHandler = {
                    operation.cancel()
                    processingTask.setTaskCompleted(success: false)
                }
            }
        )

        registerFlightPackTaskIfSupported()
        container.scheduleBackgroundTasksAsync()
    }

    private func registerFlightPackTaskIfSupported() {
        let bgSync = container.backgroundSync
        let containerRef = container
        if #available(iOS 26.0, *) {
            bgSync.registerFlightPackTask { task in
                nonisolated(unsafe) let continuedTask = task
                let operation = Task {
                    let claimedCount = await MainActor.run {
                        containerRef.claimPendingFlightPackCountForBackgroundTask()
                    }
                    // If the in-app fallback already claimed this batch, finish cleanly without double-running.
                    guard let targetCount = claimedCount else {
                        continuedTask.setTaskCompleted(success: true)
                        return
                    }
                    await containerRef.runFlightPackDownload(
                        interactive: true,
                        storyCountOverride: targetCount,
                        managedBySystemBackgroundTask: true
                    ) { progress in
                        guard !progress.isStoryStageTickOnly else { return }
                        let totalUnits = Int64(max(1, progress.total))
                        let completedUnits = Int64(min(progress.completed, max(1, progress.total)))
                        continuedTask.progress.totalUnitCount = totalUnits
                        switch progress.phase {
                        case .downloading:
                            continuedTask.progress.completedUnitCount = max(continuedTask.progress.completedUnitCount, completedUnits)
                            continuedTask.updateTitle(
                                "Downloading Posts (\(progress.completed)/\(progress.total))",
                                subtitle: progress.currentTitle
                            )
                        case .processing:
                            continuedTask.progress.completedUnitCount = completedUnits
                            continuedTask.updateTitle(
                                "Formatting Posts (\(progress.completed)/\(progress.total))",
                                subtitle: progress.currentTitle
                            )
                        case .downloadedAwaitingForeground:
                            continuedTask.progress.completedUnitCount = totalUnits
                            continuedTask.updateTitle(
                                "Downloaded Posts",
                                subtitle: "Open Threadbare to finish formatting offline"
                            )
                        case .complete:
                            continuedTask.progress.completedUnitCount = totalUnits
                            continuedTask.updateTitle(
                                "Offline Pack Ready",
                                subtitle: progress.currentTitle
                            )
                        }
                    }
                    continuedTask.setTaskCompleted(success: true)
                }
                continuedTask.expirationHandler = {
                    operation.cancel()
                    continuedTask.setTaskCompleted(success: false)
                }
            }
        }
    }

    private func processShareExtensionQueue() async {
        let queued = (try? await container.repository.drainSharedQueue()) ?? []
        guard !queued.isEmpty else { return }
        for item in queued {
            if let hnID = URLSanitizer.extractHackerNewsItemID(from: item.url),
               let resolved = try? await container.firebase.fetchStoryResolvingComment(id: hnID) {
                var bookmarked = resolved.story
                bookmarked.isBookmarked = true
                try? await container.repository.ensureStoryExists(bookmarked)
                try? await container.repository.updateBookmarkFlag(storyID: bookmarked.id, isBookmarked: true)
                _ = try? await container.syncCoordinator.archiveSingleStory(
                    bookmarked,
                    settings: container.downloadSettings
                )
                continue
            }
            let syntheticStory = Story(
                id: URLSanitizer.stableSyntheticID(for: item.url),
                title: item.title ?? item.url.host ?? "Saved Link",
                url: item.url,
                author: "Saved from Safari",
                score: 0,
                commentCount: 0,
                createdAt: item.addedAt,
                isBookmarked: true
            )
            try? await container.repository.ensureStoryExists(syntheticStory)
            try? await container.repository.updateBookmarkFlag(storyID: syntheticStory.id, isBookmarked: true)
            try? await container.repository.setSavedExternalFlag(storyID: syntheticStory.id, isSaved: true)
            _ = try? await container.syncCoordinator.archiveSingleStory(
                syntheticStory,
                settings: container.downloadSettings
            )
        }
        container.notifyLibraryChanged()
        container.scheduleWidgetReload()
        container.scheduleAutoCloudSync()
    }
}
