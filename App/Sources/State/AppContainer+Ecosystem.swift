import ArticleArchiver
import Foundation
import OfflineStorage
import os
import UIKit
import WidgetKit

private let storageLog = Logger(subsystem: "com.threadbare.app", category: "Storage")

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
    /// as many of `downloadSettings.storiesPerSync` raw posts (HTML/PDF/images/comments) as complete
    /// within a 22-second soft deadline so the task finishes cleanly before iOS's ~30s cutoff.
    func runBackgroundRefreshSync() async -> Bool {
        await runBackgroundSyncBatch(kind: .refresh, softTimeoutSeconds: 22)
    }

    /// Runs scheduled `BGProcessingTask` archive sync (full `storiesPerSync` raw downloads only so iOS
    /// background tasks never hang on WebKit/Apple Intelligence; Phase 2 formats offline when reopened).
    func runBackgroundArchiveSync() async -> Bool {
        await runBackgroundSyncBatch(kind: .processing, softTimeoutSeconds: nil)
    }
}

private extension AppContainer {
    func runBackgroundSyncBatch(
        kind: BackgroundTaskKind,
        softTimeoutSeconds: TimeInterval?
    ) async -> Bool {
        guard activeSyncProgress == nil, activeFlightPackRunID == nil else { return true }
        guard !isUsingFallbackStorage else {
            backgroundSync.recordRunOutcome(
                kind: kind,
                downloadedCount: 0,
                outcome: "Skipped (Storage locked)",
                completedSync: false
            )
            refreshBackgroundSyncStatus()
            return true
        }
        let effectiveSettings = downloadSettings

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
            if UIApplication.shared.applicationState == .active {
                Task { @MainActor [weak self] in
                    await self?.resumePendingOfflineProcessing()
                }
            }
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

struct OpenedStorage {
    let database: DatabaseManager
    let fileStore: ArchiveFileStore
    let isFallback: Bool
}

extension AppContainer {
    static func openStorage(preferredDirectory: URL) -> OpenedStorage {
        let fallbackDir = FileManager.default.temporaryDirectory.appendingPathComponent("Threadbare", isDirectory: true)
        for (index, directory) in [preferredDirectory, fallbackDir].enumerated() {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                ensureBackgroundAccessibleProtection(at: directory)
                let dbURL = directory.appendingPathComponent("threadbare.sqlite")
                migrateLegacyDatabaseIfNeeded(in: directory, destination: dbURL)
                let database = try DatabaseManager(databaseURL: dbURL)
                ensureBackgroundAccessibleDatabaseFiles(at: dbURL)
                let fileStore = try ArchiveFileStore(baseDirectory: directory)
                return OpenedStorage(database: database, fileStore: fileStore, isFallback: index > 0)
            } catch {
                storageLog.error("Failed opening storage at \(directory.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
        }
        fatalError("Unable to initialize Threadbare SQLite storage in Application Support or temporary directory.")
    }

    private static func ensureBackgroundAccessibleProtection(at directory: URL) {
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: directory.path
        )
    }

    private static func ensureBackgroundAccessibleDatabaseFiles(at dbURL: URL) {
        let dir = dbURL.deletingLastPathComponent()
        let baseName = dbURL.lastPathComponent
        for suffix in ["", "-wal", "-shm"] {
            let fileURL = dir.appendingPathComponent("\(baseName)\(suffix)")
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: fileURL.path
                )
            }
        }
    }

    private static func migrateLegacyDatabaseIfNeeded(in directory: URL, destination: URL) {
        let fileManager = FileManager.default
        let legacyDB = directory.appendingPathComponent("offlinehn.sqlite")
        guard !fileManager.fileExists(atPath: destination.path),
              fileManager.fileExists(atPath: legacyDB.path) else { return }
        for suffix in ["", "-wal", "-shm"] {
            let source = directory.appendingPathComponent("offlinehn.sqlite\(suffix)")
            let target = directory.appendingPathComponent("threadbare.sqlite\(suffix)")
            if fileManager.fileExists(atPath: source.path) {
                try? fileManager.moveItem(at: source, to: target)
            }
        }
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
