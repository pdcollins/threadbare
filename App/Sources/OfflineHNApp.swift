import ArticleArchiver
import AudioReader
import BackgroundTasks
import HNCore
import OfflineStorage
import SwiftUI

@main
struct OfflineHNApp: App {
    @State private var container = AppContainer()
    @State private var selectedStory: Story?
    @Environment(\.scenePhase) private var scenePhase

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
                        container.backgroundSync.scheduleBackgroundTasks(settings: container.downloadSettings)
                    } else if phase == .active {
                        Task { await processShareExtensionQueue() }
                    }
                }
                .onContinueUserActivity("\(Bundle.main.bundleIdentifier ?? "com.example.offlinehn").viewStory") { activity in
                    if let storyID = activity.userInfo?["storyID"] as? Int {
                        Task {
                            let all = (try? await container.repository.fetchStories(limit: 200)) ?? []
                            selectedStory = all.first(where: { $0.id == storyID })
                        }
                    }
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
                    _ = try? await syncCoordinator.syncTopStories(settings: currentSettings)
                    bgSync.scheduleBackgroundTasks(settings: currentSettings)
                    processingTask.setTaskCompleted(success: true)
                }
                processingTask.expirationHandler = {
                    operation.cancel()
                    processingTask.setTaskCompleted(success: false)
                }
            }
        )
    }

    private func processShareExtensionQueue() async {
        let queued = (try? await container.repository.drainSharedQueue()) ?? []
        for item in queued {
            let syntheticStory = Story(
                id: Int(abs(item.url.absoluteString.hashValue % 900_000_000)) + 100_000_000,
                title: item.title ?? item.url.host ?? "Saved Link",
                url: item.url,
                author: "Saved from Safari",
                score: 0,
                commentCount: 0,
                createdAt: item.addedAt,
                isBookmarked: true
            )
            try? await container.repository.upsertStories([syntheticStory], for: .top)
            _ = try? await container.syncCoordinator.archiveSingleStory(
                syntheticStory,
                settings: container.downloadSettings
            )
        }
    }
}
