import Foundation
import HNCore

public enum BackgroundCadence: String, CaseIterable, Codable, Sendable, Identifiable {
    case off
    case hourly
    case every3Hours
    case every6Hours
    case every12Hours
    case daily

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .off: "Off"
        case .hourly: "Every 1 Hour (Opportunistic)"
        case .every3Hours: "Every 3 Hours"
        case .every6Hours: "Every 6 Hours"
        case .every12Hours: "Every 12 Hours"
        case .daily: "Daily"
        }
    }

    public var minimumIntervalSeconds: TimeInterval? {
        switch self {
        case .off: nil
        case .hourly: 3600
        case .every3Hours: 10_800
        case .every6Hours: 21_600
        case .every12Hours: 43_200
        case .daily: 86_400
        }
    }
}

public enum ArchiveMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case readerWithImages
    case fullWebArchive

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .readerWithImages: "Clean Reader + Local Images"
        case .fullWebArchive: "Full-Page WebArchive"
        }
    }
}

public struct DownloadSettings: Codable, Sendable, Equatable {
    public var cadence: BackgroundCadence = .every6Hours
    public var storiesPerSync: Int = 30
    public var feedsToSync: Set<FeedType> = [.top]
    public var archiveMode: ArchiveMode = .readerWithImages
    public var includeComments: Bool = true
    public var maxCommentsPerStory: Int = 300
    public var wifiOnly: Bool = true
    public var chargingOnly: Bool = false
    public var respectLowPowerMode: Bool = true
    public var respectLowDataMode: Bool = true
    public var stripTrackersBeforeArchive: Bool = true
    public var enableOnDeviceIntelligenceCleaning: Bool = false
    public var enableIntelligenceImageFiltering: Bool = true
    public var maxPDFSizeMB: Int = 15
    public var maxStorageBudgetMB: Int = 500
    public var mutedDomains: [String] = []

    public init() {}

    public var maxStorageBytes: Int64 { Int64(maxStorageBudgetMB) * 1_024 * 1_024 }
    public var maxPDFBytes: Int64 { Int64(maxPDFSizeMB) * 1_024 * 1_024 }
}
