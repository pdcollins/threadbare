import ArticleArchiver
import Foundation
import os
import UIKit
import WidgetKit

public extension AppContainer {
    /// Debounces automatic CloudKit Private DB syncs when iCloud Sync is enabled and online.
    func scheduleAutoCloudSync(delaySeconds: Double = 2.0) {
        guard iCloudSyncEnabled, isOnline else { return }
        autoCloudSyncTask?.cancel()
        autoCloudSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, let self, self.iCloudSyncEnabled, self.isOnline else { return }
            self.autoCloudSyncTask = nil
            try? await self.syncWithPrivateCloud()
        }
    }

    /// Debounces WidgetKit timeline reloads after new stories are archived or cleared offline.
    func scheduleWidgetReload() {
        widgetReloadTask?.cancel()
        widgetReloadTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    /// Runs periodic `BGAppRefreshTask` sync during the day: refreshes configured feeds and downloads
    /// up to 10 raw posts (HTML/PDF/images/comments) within a 20-second soft deadline so the task
    /// consistently finishes before iOS's ~30s cutoff and preserves a high background scheduling score.
    func runBackgroundRefreshSync() async -> Bool {
        let storyLimit = min(downloadSettings.storiesPerSync, 10)
        return await runBackgroundSyncBatch(
            kind: .refresh,
            storyCountLimit: storyLimit,
            softTimeoutSeconds: 20
        )
    }

    /// Runs scheduled `BGProcessingTask` archive sync (full `storiesPerSync` raw downloads only so iOS
    /// background tasks never hang on WebKit/Apple Intelligence; Phase 2 formats offline when reopened).
    func runBackgroundArchiveSync() async -> Bool {
        await runBackgroundSyncBatch(
            kind: .processing,
            storyCountLimit: nil,
            softTimeoutSeconds: nil
        )
    }
}

private extension AppContainer {
    func runBackgroundSyncBatch(
        kind: BackgroundTaskKind,
        storyCountLimit: Int?,
        softTimeoutSeconds: TimeInterval?
    ) async -> Bool {
        guard activeSyncProgress == nil, activeFlightPackRunID == nil else { return true }
        var effectiveSettings = downloadSettings
        if let storyCountLimit {
            effectiveSettings.storiesPerSync = max(1, min(effectiveSettings.storiesPerSync, storyCountLimit))
        }

        let isCharging = currentDeviceIsCharging()
        if let skipReason = await syncCoordinator.backgroundPreflightSkipReason(
            settings: effectiveSettings,
            isCharging: isCharging
        ) {
            backgroundSync.recordRunOutcome(
                kind: kind,
                downloadedCount: 0,
                outcome: skipReason,
                completedSync: false
            )
            refreshBackgroundSyncStatus()
            return true
        }

        let runID = UUID()
        activeFlightPackRunID = runID
        activeBatchTrackedStoryIDs = []
        defer {
            if activeFlightPackRunID == runID {
                activeFlightPackRunID = nil
                activeBatchTrackedStoryIDs.removeAll()
                activeSyncProgress = nil
            }
        }

        let (syncedCount, didSoftTimeout) = await executeBackgroundDownload(
            settings: effectiveSettings,
            softTimeoutSeconds: softTimeoutSeconds
        )
        return await finalizeBackgroundSyncRun(
            kind: kind,
            syncedCount: syncedCount,
            didSoftTimeout: didSoftTimeout
        )
    }

    func finalizeBackgroundSyncRun(
        kind: BackgroundTaskKind,
        syncedCount: Int,
        didSoftTimeout: Bool
    ) async -> Bool {
        try? await repository.repairStaleDownloadingStatuses(fileStore: fileStore)
        let didExternallyCancel = Task.isCancelled
        let outcome = Self.backgroundSyncOutcomeLabel(
            syncedCount: syncedCount,
            didSoftTimeout: didSoftTimeout,
            didExternallyCancel: didExternallyCancel
        )
        let completedSync = !didExternallyCancel || syncedCount > 0
        backgroundSync.recordRunOutcome(
            kind: kind,
            downloadedCount: syncedCount,
            outcome: outcome,
            completedSync: completedSync
        )
        refreshBackgroundSyncStatus()
        if syncedCount > 0 {
            notifyLibraryChanged()
            scheduleWidgetReload()
        }
        return completedSync
    }

    func executeBackgroundDownload(
        settings: DownloadSettings,
        softTimeoutSeconds: TimeInterval?
    ) async -> (syncedCount: Int, didSoftTimeout: Bool) {
        let coordinator = syncCoordinator
        let syncTask = Task {
            (try? await coordinator.syncTopStories(
                settings: settings,
                downloadOnly: true,
                refreshFeedsFirst: true,
                canContinueProcessing: { false },
                onProgress: nil
            )) ?? 0
        }

        let timedOutFlag = BackgroundTimeoutFlag()
        let timeoutTask: Task<Void, Never>? = softTimeoutSeconds.map { seconds in
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { return }
                timedOutFlag.markTimedOut()
                syncTask.cancel()
            }
        }

        let syncedCount = await withTaskCancellationHandler {
            await syncTask.value
        } onCancel: {
            syncTask.cancel()
        }
        timeoutTask?.cancel()
        return (syncedCount, timedOutFlag.didTimeOut)
    }

    func currentDeviceIsCharging() -> Bool {
        let device = UIDevice.current
        let wasMonitoring = device.isBatteryMonitoringEnabled
        if !wasMonitoring { device.isBatteryMonitoringEnabled = true }
        let state = device.batteryState
        if !wasMonitoring { device.isBatteryMonitoringEnabled = false }
        return state == .charging || state == .full
    }

    static func backgroundSyncOutcomeLabel(
        syncedCount: Int,
        didSoftTimeout: Bool,
        didExternallyCancel: Bool
    ) -> String {
        if syncedCount > 0 {
            let noun = syncedCount == 1 ? "post" : "posts"
            if didSoftTimeout || didExternallyCancel {
                return "Saved \(syncedCount) \(noun) (more queued)"
            }
            return "Saved \(syncedCount) \(noun)"
        }
        if didExternallyCancel { return "Expired before saving" }
        if didSoftTimeout { return "Timed out checking feeds" }
        return "Already up to date"
    }
}

private final class BackgroundTimeoutFlag: Sendable {
    private let flag = OSAllocatedUnfairLock<Bool>(initialState: false)

    var didTimeOut: Bool {
        flag.withLock { $0 }
    }

    func markTimedOut() {
        flag.withLock { $0 = true }
    }
}
