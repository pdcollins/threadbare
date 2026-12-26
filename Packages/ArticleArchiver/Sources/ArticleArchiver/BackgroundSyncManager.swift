import BackgroundTasks
import Foundation
import HNCore
import OfflineStorage
import os

private let bgLog = Logger(subsystem: "com.threadbare.archiver", category: "BackgroundSync")

/// Ensures `BGTask.setTaskCompleted(success:)` is invoked at most once even when
/// normal completion and `expirationHandler` race on different threads.
public final class BGTaskCompletionGate: Sendable {
    private let completedLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    private nonisolated(unsafe) let task: BGTask

    public init(task: BGTask) {
        self.task = task
    }

    public func complete(success: Bool) {
        let shouldComplete = completedLock.withLock { alreadyCompleted -> Bool in
            guard !alreadyCompleted else { return false }
            alreadyCompleted = true
            return true
        }
        if shouldComplete {
            task.setTaskCompleted(success: success)
        }
    }
}

/// Coordinates iOS's 3-tier background execution model:
/// 1. BGAppRefreshTask (periodic daytime feed refresh + bounded raw article download)
/// 2. BGProcessingTask (longer full batch article & comment archiving, charging/Wi-Fi aware)
/// 3. BGContinuedProcessingTask (iOS 26+ user-initiated "Flight Pack" downloads with live progress)
public final class BackgroundSyncManager: Sendable {
    public static let statusDefaultsKey = "threadbare.backgroundSyncStatus"
    public let refreshIdentifier: String
    public let processingIdentifier: String
    public let flightPackIdentifier: String

    private let registrationLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let flightPackRegistrationLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let cachedSettingsLock: OSAllocatedUnfairLock<DownloadSettings>
    private let scheduleQueue = DispatchQueue(label: "com.threadbare.bgtask-scheduler", qos: .utility)

    public init(bundleIdentifier: String, initialSettings: DownloadSettings? = nil) {
        self.refreshIdentifier = "\(bundleIdentifier).refresh"
        self.processingIdentifier = "\(bundleIdentifier).archive"
        self.flightPackIdentifier = "\(bundleIdentifier).flightpack"
        let resolvedSettings = initialSettings ?? Self.loadPersistedDownloadSettings() ?? DownloadSettings()
        self.cachedSettingsLock = OSAllocatedUnfairLock<DownloadSettings>(initialState: resolvedSettings)
    }

    public func updateCachedSettings(_ settings: DownloadSettings) {
        cachedSettingsLock.withLock { $0 = settings }
    }

    public func cachedSettings() -> DownloadSettings {
        cachedSettingsLock.withLock { $0 }
    }

    public func loadStatus() -> BackgroundSyncStatus {
        guard let data = UserDefaults.standard.data(forKey: Self.statusDefaultsKey),
              let decoded = try? JSONDecoder().decode(BackgroundSyncStatus.self, from: data) else {
            return BackgroundSyncStatus()
        }
        return decoded
    }

    public func recordRunOutcome(
        kind: BackgroundTaskKind,
        downloadedCount: Int,
        outcome: String,
        completedSync: Bool,
        now: Date = .now
    ) {
        var status = loadStatus()
        status.lastAttemptDate = now
        status.lastTaskKind = kind
        status.lastDownloadedCount = downloadedCount
        status.lastOutcome = outcome
        if completedSync {
            status.lastSuccessDate = now
        }
        saveStatus(status)
        bgLog.info("Background \(kind.rawValue, privacy: .public) finished: \(outcome, privacy: .public)")
    }

    public func registerTasks(
        onRefresh: @escaping @Sendable (BGAppRefreshTask) -> Void,
        onArchive: @escaping @Sendable (BGProcessingTask) -> Void
    ) {
        let shouldRegister = registrationLock.withLock { registered -> Bool in
            guard !registered else { return false }
            registered = true
            return true
        }
        guard shouldRegister else { return }

        let refreshRegistered = BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshIdentifier, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            onRefresh(refreshTask)
        }
        let archiveRegistered = BGTaskScheduler.shared.register(forTaskWithIdentifier: processingIdentifier, using: nil) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            onArchive(processingTask)
        }
        bgLog.info("Registered BGTasks refresh=\(refreshRegistered) archive=\(archiveRegistered)")
    }

    @available(iOS 26.0, *)
    public func registerFlightPackTask(
        onFlightPack: @escaping @Sendable (BGContinuedProcessingTask) -> Void
    ) {
        let shouldRegister = flightPackRegistrationLock.withLock { registered -> Bool in
            guard !registered else { return false }
            registered = true
            return true
        }
        guard shouldRegister else { return }

        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: flightPackIdentifier, using: nil) { task in
            guard let continuedTask = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            onFlightPack(continuedTask)
        }
        bgLog.info("Registered BGContinuedProcessingTask flightpack=\(registered)")
    }

    /// Synchronously schedules the next run of the task that just launched (per Apple's
    /// BGTaskScheduler guidelines so expiration can never break the chain) and asynchronously
    /// ensures the companion task is scheduled without resetting its pending deadline.
    public func rescheduleAfterTaskLaunch(kind: BackgroundTaskKind, settings: DownloadSettings) {
        updateCachedSettings(settings)
        guard let interval = settings.cadence.minimumIntervalSeconds else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: refreshIdentifier)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: processingIdentifier)
            return
        }

        let nextDate = Date(timeIntervalSinceNow: interval)
        switch kind {
        case .refresh:
            submitRefreshRequest(earliestBeginDate: nextDate)
        case .processing:
            submitProcessingRequest(earliestBeginDate: nextDate, requiresExternalPower: settings.chargingOnly)
        }
        scheduleBackgroundTasks(
            settings: settings,
            forceRefresh: false,
            forceProcessing: false,
            reason: .ensureScheduled
        )
    }

    public func scheduleBackgroundTasks(
        settings: DownloadSettings,
        forceRefresh: Bool = false,
        forceProcessing: Bool = false,
        reason: BackgroundScheduleReason = .ensureScheduled
    ) {
        updateCachedSettings(settings)
        guard settings.cadence.minimumIntervalSeconds != nil else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: refreshIdentifier)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: processingIdentifier)
            clearScheduleError()
            return
        }

        BGTaskScheduler.shared.getPendingTaskRequests { [weak self] pending in
            guard let self else { return }
            let existingRefresh = pending.first { $0.identifier == self.refreshIdentifier }
            let existingProcessing = pending.first { $0.identifier == self.processingIdentifier } as? BGProcessingTaskRequest
            let snapshot = PendingTaskSnapshot(
                refreshDate: existingRefresh?.earliestBeginDate,
                processingDate: existingProcessing?.earliestBeginDate,
                processingRequiresPower: existingProcessing?.requiresExternalPower
            )
            self.scheduleQueue.async {
                self.applyPendingSchedulePlan(
                    snapshot: snapshot,
                    settings: settings,
                    forceRefresh: forceRefresh,
                    forceProcessing: forceProcessing,
                    reason: reason
                )
            }
        }
    }

    /// iOS 26+ user-initiated continued processing for "Download Top N Now" before a flight.
    @available(iOS 26.0, *)
    public func submitFlightPackTask(title: String = "Downloading Hacker News Offline Pack") throws {
        let request = BGContinuedProcessingTaskRequest(
            identifier: flightPackIdentifier,
            title: title,
            subtitle: "Archiving posts and comments for offline reading"
        )
        try BGTaskScheduler.shared.submit(request)
    }
}

private struct PendingTaskSnapshot: Sendable {
    let refreshDate: Date?
    let processingDate: Date?
    let processingRequiresPower: Bool?
}

private extension BackgroundSyncManager {
    func applyPendingSchedulePlan(
        snapshot: PendingTaskSnapshot,
        settings: DownloadSettings,
        forceRefresh: Bool,
        forceProcessing: Bool,
        reason: BackgroundScheduleReason
    ) {
        let status = loadStatus()

        let plan = BackgroundSchedulePolicy.makePlan(BackgroundSchedulePolicy.Request(
            now: .now,
            settings: settings,
            lastSuccessDate: status.lastSuccessDate,
            pendingRefreshDate: snapshot.refreshDate,
            pendingProcessingDate: snapshot.processingDate,
            pendingProcessingRequiresPower: snapshot.processingRequiresPower,
            forceRefresh: forceRefresh,
            forceProcessing: forceProcessing,
            reason: reason
        ))

        switch plan.refresh {
        case .cancel:
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: refreshIdentifier)
        case .keepExisting:
            break
        case let .submit(earliestBeginDate):
            submitRefreshRequest(earliestBeginDate: earliestBeginDate)
        }

        switch plan.processing {
        case .cancel:
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: processingIdentifier)
        case .keepExisting:
            break
        case let .submit(earliestBeginDate):
            submitProcessingRequest(
                earliestBeginDate: earliestBeginDate,
                requiresExternalPower: plan.processingRequiresPower
            )
        }
    }

    func submitRefreshRequest(earliestBeginDate: Date) {
        let request = BGAppRefreshTaskRequest(identifier: refreshIdentifier)
        request.earliestBeginDate = earliestBeginDate
        do {
            try BGTaskScheduler.shared.submit(request)
            clearScheduleError()
            bgLog.info("Scheduled BGAppRefreshTask for \(earliestBeginDate.formatted(), privacy: .public)")
        } catch {
            recordScheduleError(error, identifier: refreshIdentifier)
        }
    }

    func submitProcessingRequest(earliestBeginDate: Date, requiresExternalPower: Bool) {
        let request = BGProcessingTaskRequest(identifier: processingIdentifier)
        request.earliestBeginDate = earliestBeginDate
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = requiresExternalPower
        do {
            try BGTaskScheduler.shared.submit(request)
            clearScheduleError()
            bgLog.info("Scheduled BGProcessingTask for \(earliestBeginDate.formatted(), privacy: .public) power=\(requiresExternalPower)")
        } catch {
            recordScheduleError(error, identifier: processingIdentifier)
        }
    }

    func recordScheduleError(_ error: Error, identifier: String) {
        bgLog.error("Failed submitting BGTask \(identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
        var status = loadStatus()
        status.lastScheduleError = error.localizedDescription
        saveStatus(status)
    }

    func clearScheduleError() {
        var status = loadStatus()
        guard status.lastScheduleError != nil else { return }
        status.lastScheduleError = nil
        saveStatus(status)
    }

    func saveStatus(_ status: BackgroundSyncStatus) {
        if let data = try? JSONEncoder().encode(status) {
            UserDefaults.standard.set(data, forKey: Self.statusDefaultsKey)
        }
    }

    static func loadPersistedDownloadSettings() -> DownloadSettings? {
        guard let data = UserDefaults.standard.data(forKey: "downloadSettings") else { return nil }
        return try? JSONDecoder().decode(DownloadSettings.self, from: data)
    }
}
