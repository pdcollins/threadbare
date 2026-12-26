import Foundation

public enum BackgroundTaskKind: String, Codable, Sendable {
    case refresh
    case processing

    public var label: String {
        switch self {
        case .refresh: "App Refresh"
        case .processing: "Background Processing"
        }
    }
}

public enum BackgroundScheduleReason: Sendable {
    case ensureScheduled
    case cadenceChanged
    case afterTaskLaunch
}

public struct BackgroundSyncStatus: Codable, Sendable, Equatable {
    public var lastAttemptDate: Date?
    public var lastSuccessDate: Date?
    public var lastDownloadedCount: Int
    public var lastTaskKind: BackgroundTaskKind?
    public var lastOutcome: String?
    public var lastScheduleError: String?

    public init(
        lastAttemptDate: Date? = nil,
        lastSuccessDate: Date? = nil,
        lastDownloadedCount: Int = 0,
        lastTaskKind: BackgroundTaskKind? = nil,
        lastOutcome: String? = nil,
        lastScheduleError: String? = nil
    ) {
        self.lastAttemptDate = lastAttemptDate
        self.lastSuccessDate = lastSuccessDate
        self.lastDownloadedCount = lastDownloadedCount
        self.lastTaskKind = lastTaskKind
        self.lastOutcome = lastOutcome
        self.lastScheduleError = lastScheduleError
    }
}

/// Pure, unit-testable scheduling planner that preserves existing pending `BGTaskRequest`s
/// so foreground launches, app backgrounding, and `BGAppRefreshTask` executions never starve
/// or push forward pending `BGProcessingTask` / `BGAppRefreshTask` requests.
public enum BackgroundSchedulePolicy {
    public enum TaskAction: Equatable, Sendable {
        case cancel
        case keepExisting
        case submit(earliestBeginDate: Date)
    }

    public struct Plan: Equatable, Sendable {
        public let refresh: TaskAction
        public let processing: TaskAction
        public let processingRequiresPower: Bool
    }

    public struct Request: Sendable {
        public let now: Date
        public let settings: DownloadSettings
        public let lastSuccessDate: Date?
        public let pendingRefreshDate: Date?
        public let pendingProcessingDate: Date?
        public let pendingProcessingRequiresPower: Bool?
        public let forceRefresh: Bool
        public let forceProcessing: Bool
        public let reason: BackgroundScheduleReason

        public init(
            now: Date,
            settings: DownloadSettings,
            lastSuccessDate: Date?,
            pendingRefreshDate: Date?,
            pendingProcessingDate: Date?,
            pendingProcessingRequiresPower: Bool?,
            forceRefresh: Bool,
            forceProcessing: Bool,
            reason: BackgroundScheduleReason
        ) {
            self.now = now
            self.settings = settings
            self.lastSuccessDate = lastSuccessDate
            self.pendingRefreshDate = pendingRefreshDate
            self.pendingProcessingDate = pendingProcessingDate
            self.pendingProcessingRequiresPower = pendingProcessingRequiresPower
            self.forceRefresh = forceRefresh
            self.forceProcessing = forceProcessing
            self.reason = reason
        }
    }

    public static let minimumInitialDelaySeconds: TimeInterval = 15 * 60

    public static func makePlan(_ request: Request) -> Plan {
        guard let interval = request.settings.cadence.minimumIntervalSeconds else {
            return Plan(refresh: .cancel, processing: .cancel, processingRequiresPower: request.settings.chargingOnly)
        }

        let refreshAction = decideAction(
            request: request,
            interval: interval,
            existingDate: request.pendingRefreshDate,
            constraintsMatch: true,
            force: request.forceRefresh
        )
        let processingAction = decideAction(
            request: request,
            interval: interval,
            existingDate: request.pendingProcessingDate,
            constraintsMatch: request.pendingProcessingRequiresPower == request.settings.chargingOnly,
            force: request.forceProcessing
        )
        return Plan(
            refresh: refreshAction,
            processing: processingAction,
            processingRequiresPower: request.settings.chargingOnly
        )
    }

    public static func nextEarliestBeginDate(
        now: Date,
        interval: TimeInterval,
        lastSuccessDate: Date?,
        reason: BackgroundScheduleReason
    ) -> Date {
        if reason == .afterTaskLaunch {
            return now.addingTimeInterval(interval)
        }
        let minDelay = min(interval, minimumInitialDelaySeconds)
        let floorDate = now.addingTimeInterval(minDelay)
        guard let lastSuccessDate else { return floorDate }
        let dueDate = lastSuccessDate.addingTimeInterval(interval)
        if dueDate <= floorDate {
            return floorDate
        }
        return min(dueDate, now.addingTimeInterval(interval))
    }

    private static func decideAction(
        request: Request,
        interval: TimeInterval,
        existingDate: Date?,
        constraintsMatch: Bool,
        force: Bool
    ) -> TaskAction {
        let maxAllowedExistingDate = request.now.addingTimeInterval(interval + 60)
        if !force, let existingDate, constraintsMatch, existingDate <= maxAllowedExistingDate {
            return .keepExisting
        }
        let effectiveReason: BackgroundScheduleReason = force ? request.reason : .ensureScheduled
        let targetDate = nextEarliestBeginDate(
            now: request.now,
            interval: interval,
            lastSuccessDate: request.lastSuccessDate,
            reason: effectiveReason
        )
        return .submit(earliestBeginDate: targetDate)
    }
}
