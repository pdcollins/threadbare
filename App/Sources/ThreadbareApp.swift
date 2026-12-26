import ArticleArchiver
import AudioReader
import BackgroundTasks
import CoreSpotlight
import HNCore
import OfflineStorage
import SwiftUI
import UIKit

@main
struct ThreadbareApp: App {
    @State private var container: AppContainer
    @State private var selectedStory: Story?
    @State private var foregroundResumeTask: Task<Void, Never>?
    @State private var foregroundCloudSyncTask: Task<Void, Never>?
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let initializedContainer = AppContainer()
        Self.registerBackgroundTasks(container: initializedContainer)
        self._container = State(initialValue: initializedContainer)
    }

    private var handoffActivityType: String {
        "\(Bundle.main.bundleIdentifier ?? "com.example.threadbare").viewStory"
    }

    var body: some Scene {
        WindowGroup {
            RootNavigationView(selectedStory: $selectedStory)
                .environment(container)
                .environment(container.audioReader)
                .onChange(of: scenePhase, initial: true) { oldPhase, phase in
                    if phase == .background && oldPhase != .background {
                        foregroundResumeTask?.cancel()
                        foregroundResumeTask = nil
                        foregroundCloudSyncTask?.cancel()
                        foregroundCloudSyncTask = nil
                        container.audioReader.persistSessionState()
                        container.scheduleBackgroundTasksAsync()
                    } else if phase == .active {
                        container.refreshBackgroundSyncStatus()
                        container.warmUpBackgroundAssetsIfNeeded()
                        foregroundResumeTask?.cancel()
                        foregroundResumeTask = Task.detached(priority: .userInitiated) {
                            try? await Task.sleep(for: .milliseconds(400))
                            guard !Task.isCancelled else { return }
                            await processShareExtensionQueue()
                            guard !Task.isCancelled else { return }
                            await container.resumePendingOfflineProcessing()
                        }
                        foregroundCloudSyncTask?.cancel()
                        foregroundCloudSyncTask = Task.detached(priority: .background) {
                            // Let initial feed render and user scrolling settle before automatic cloud sync.
                            try? await Task.sleep(for: .seconds(4.0))
                            guard !Task.isCancelled else { return }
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
                #if DEBUG
                .task {
                    if let url = QALaunchConfiguration.current.initialDeepLinkURL,
                       let storyID = URLSanitizer.extractHackerNewsItemID(from: url) {
                        openStory(id: storyID)
                    }
                }
                #endif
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

    private static func registerBackgroundTasks(container containerRef: AppContainer) {
        let bgSync = containerRef.backgroundSync

        bgSync.registerTasks(
            onRefresh: { task in
                let initialSettings = bgSync.cachedSettings()
                bgSync.rescheduleAfterTaskLaunch(kind: .refresh, settings: initialSettings)
                Self.executeManagedBackgroundTask(task) {
                    await containerRef.runBackgroundRefreshSync()
                }
            },
            onArchive: { task in
                let initialSettings = bgSync.cachedSettings()
                bgSync.rescheduleAfterTaskLaunch(kind: .processing, settings: initialSettings)
                Self.executeManagedBackgroundTask(task) {
                    await containerRef.runBackgroundArchiveSync()
                }
            }
        )

        registerFlightPackTaskIfSupported(container: containerRef)
        if UIApplication.shared.applicationState != .background {
            containerRef.scheduleBackgroundTasksAsync()
        }
    }

    nonisolated private static func executeManagedBackgroundTask(
        _ task: BGTask,
        work: @escaping @Sendable () async -> Bool
    ) {
        let gate = BGTaskCompletionGate(task: task)
        let operation = Task {
            let succeeded = await work()
            gate.complete(success: succeeded)
        }
        task.expirationHandler = {
            operation.cancel()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) {
                gate.complete(success: false)
            }
        }
    }

    private static func registerFlightPackTaskIfSupported(container containerRef: AppContainer) {
        let bgSync = containerRef.backgroundSync
        if #available(iOS 26.0, *) {
            bgSync.registerFlightPackTask { task in
                nonisolated(unsafe) let continuedTask = task
                let gate = BGTaskCompletionGate(task: task)
                let operation = Task {
                    let claimed = await MainActor.run {
                        containerRef.claimPendingFlightPackForBackgroundTask()
                    }
                    guard let claimed else {
                        gate.complete(success: true)
                        return
                    }
                    await containerRef.runFlightPackDownload(
                        interactive: true,
                        storyCountOverride: claimed.count,
                        managedBySystemBackgroundTask: true,
                        runID: claimed.runID
                    ) { progress in
                        Self.applyFlightPackTaskProgress(progress, to: continuedTask)
                    }
                    gate.complete(success: !Task.isCancelled)
                }
                Task { @MainActor in
                    containerRef.attachPendingBackgroundFlightPackTask(operation)
                }
                continuedTask.expirationHandler = {
                    operation.cancel()
                    gate.complete(success: false)
                }
            }
        }
    }

    @available(iOS 26.0, *)
    nonisolated private static func applyFlightPackTaskProgress(_ progress: SyncProgress, to continuedTask: BGContinuedProcessingTask) {
        guard !progress.isStoryStageTickOnly else { return }
        let totalUnits = Int64(max(1, progress.total))
        let completedUnits = Int64(min(progress.completed, max(1, progress.total)))
        continuedTask.progress.totalUnitCount = totalUnits
        switch progress.phase {
        case .downloading:
            continuedTask.progress.completedUnitCount = max(continuedTask.progress.completedUnitCount, completedUnits)
            continuedTask.updateTitle("Downloading Posts (\(progress.completed)/\(progress.total))", subtitle: progress.currentTitle)
        case .processing:
            continuedTask.progress.completedUnitCount = completedUnits
            continuedTask.updateTitle("Formatting Posts (\(progress.completed)/\(progress.total))", subtitle: progress.currentTitle)
        case .downloadedAwaitingForeground:
            continuedTask.progress.completedUnitCount = totalUnits
            continuedTask.updateTitle("Downloaded Posts", subtitle: "Open Threadbare to finish formatting offline")
        case .complete:
            continuedTask.progress.completedUnitCount = totalUnits
            continuedTask.updateTitle("Offline Pack Ready", subtitle: progress.currentTitle)
        }
    }

    private func processShareExtensionQueue() async {
        let queued = (try? await container.repository.drainSharedQueue()) ?? []
        guard !queued.isEmpty else { return }
        for item in queued {
            if let hnID = URLSanitizer.extractHackerNewsItemID(from: item.url) {
                if let resolved = try? await container.firebase.fetchStoryResolvingComment(id: hnID) {
                    var bookmarked = resolved.story
                    bookmarked.isBookmarked = true
                    try? await container.repository.ensureStoryExists(bookmarked)
                    try? await container.repository.updateBookmarkFlag(storyID: bookmarked.id, isBookmarked: true)
                    container.recordBookmarkChange(storyIDs: [bookmarked.id], isBookmarked: true)
                    _ = try? await container.syncCoordinator.archiveSingleStory(
                        bookmarked,
                        settings: container.downloadSettings
                    )
                    continue
                }
                // Preserve HN links in queue if offline so they resolve properly when connectivity returns.
                if !container.isOnline {
                    try? await container.repository.enqueueSharedURL(item.url, title: item.title)
                    continue
                }
            }
            let syntheticStory = Story(
                id: URLSanitizer.stableSyntheticID(for: item.url),
                title: item.title ?? item.url.host ?? "Saved Link",
                url: item.url,
                author: "Saved Link",
                score: 0,
                commentCount: 0,
                createdAt: item.addedAt,
                isBookmarked: true
            )
            try? await container.repository.ensureStoryExists(syntheticStory)
            try? await container.repository.updateBookmarkFlag(storyID: syntheticStory.id, isBookmarked: true)
            try? await container.repository.setSavedExternalFlag(storyID: syntheticStory.id, isSaved: true)
            container.recordBookmarkChange(storyIDs: [syntheticStory.id], isBookmarked: true)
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
