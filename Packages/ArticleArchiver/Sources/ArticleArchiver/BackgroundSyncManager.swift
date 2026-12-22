import BackgroundTasks
import Foundation
import HNCore
import OfflineStorage

/// Coordinates iOS's 3-tier background execution model:
/// 1. BGAppRefreshTask (short periodic story list refresh)
/// 2. BGProcessingTask (longer batch article & comment archiving, charging/Wi-Fi aware)
/// 3. BGContinuedProcessingTask (iOS 26+ user-initiated "Flight Pack" downloads with live progress)
public final class BackgroundSyncManager: Sendable {
    public let refreshIdentifier: String
    public let processingIdentifier: String
    public let flightPackIdentifier: String

    public init(bundleIdentifier: String) {
        self.refreshIdentifier = "\(bundleIdentifier).refresh"
        self.processingIdentifier = "\(bundleIdentifier).archive"
        self.flightPackIdentifier = "\(bundleIdentifier).flightpack"
    }

    public func registerTasks(
        onRefresh: @escaping @Sendable (BGAppRefreshTask) -> Void,
        onArchive: @escaping @Sendable (BGProcessingTask) -> Void
    ) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshIdentifier, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else { return }
            onRefresh(refreshTask)
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: processingIdentifier, using: nil) { task in
            guard let processingTask = task as? BGProcessingTask else { return }
            onArchive(processingTask)
        }
    }

    @available(iOS 26.0, *)
    public func registerFlightPackTask(
        onFlightPack: @escaping @Sendable (BGContinuedProcessingTask) -> Void
    ) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: flightPackIdentifier, using: nil) { task in
            guard let continuedTask = task as? BGContinuedProcessingTask else { return }
            onFlightPack(continuedTask)
        }
    }

    public func scheduleBackgroundTasks(settings: DownloadSettings) {
        guard let interval = settings.cadence.minimumIntervalSeconds else {
            BGTaskScheduler.shared.cancelAllTaskRequests()
            return
        }

        let refreshRequest = BGAppRefreshTaskRequest(identifier: refreshIdentifier)
        refreshRequest.earliestBeginDate = Date(timeIntervalSinceNow: interval)
        try? BGTaskScheduler.shared.submit(refreshRequest)

        let processingRequest = BGProcessingTaskRequest(identifier: processingIdentifier)
        processingRequest.earliestBeginDate = Date(timeIntervalSinceNow: interval)
        processingRequest.requiresNetworkConnectivity = true
        processingRequest.requiresExternalPower = settings.chargingOnly
        try? BGTaskScheduler.shared.submit(processingRequest)
    }

    /// iOS 26+ user-initiated continued processing for "Download Top N Now" before a flight.
    @available(iOS 26.0, *)
    public func submitFlightPackTask(title: String = "Downloading Hacker News Offline Pack") throws {
        let request = BGContinuedProcessingTaskRequest(
            identifier: flightPackIdentifier,
            title: title,
            subtitle: "Archiving stories and comments for offline reading"
        )
        try BGTaskScheduler.shared.submit(request)
    }
}
