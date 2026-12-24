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
        case .fullWebArchive: "Clean Reader + Full Page"
        }
    }
}

public enum SearchLookbackWindow: String, CaseIterable, Codable, Sendable, Identifiable {
    case last24Hours
    case last7Days
    case last30Days
    case last365Days
    case allTime

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .last24Hours: "24 Hours"
        case .last7Days: "7 Days"
        case .last30Days: "30 Days"
        case .last365Days: "1 Year"
        case .allTime: "All Time"
        }
    }

    public func cutoffDate(relativeTo now: Date = .now) -> Date? {
        switch self {
        case .last24Hours: now.addingTimeInterval(-86_400)
        case .last7Days: now.addingTimeInterval(-7 * 86_400)
        case .last30Days: now.addingTimeInterval(-30 * 86_400)
        case .last365Days: now.addingTimeInterval(-365 * 86_400)
        case .allTime: nil
        }
    }
}

public struct DownloadSettings: Codable, Sendable, Equatable {
    public var cadence: BackgroundCadence = .daily
    public var storiesPerSync: Int = 10
    public var feedsToSync: Set<FeedType> = [.top]
    public var archiveMode: ArchiveMode = .fullWebArchive
    public var includeComments: Bool = true
    public var maxCommentsPerStory: Int = 10_000
    public var wifiOnly: Bool = true
    public var chargingOnly: Bool = false
    public var respectLowPowerMode: Bool = true
    public var respectLowDataMode: Bool = true
    public var enablePredictivePrefetch: Bool = true
    public var stripTrackersBeforeArchive: Bool = true
    public var enableOnDeviceIntelligenceCleaning: Bool = false
    public var enableIntelligenceImageFiltering: Bool = true
    public var enableOfflineVideoDownloads: Bool = false
    public var maxVideoSizeMB: Int = 25
    public var maxPDFSizeMB: Int = 35
    public var maxStorageBudgetMB: Int = 500
    public var searchLookbackWindow: SearchLookbackWindow = .last24Hours
    public var hideReadStories: Bool = false
    public var openLinksInAppReader: Bool = true
    public var mutedDomains: [String] = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cadence = try container.decodeIfPresent(BackgroundCadence.self, forKey: .cadence) ?? .daily
        storiesPerSync = try container.decodeIfPresent(Int.self, forKey: .storiesPerSync) ?? 10
        feedsToSync = try container.decodeIfPresent(Set<FeedType>.self, forKey: .feedsToSync) ?? [.top]
        archiveMode = try container.decodeIfPresent(ArchiveMode.self, forKey: .archiveMode) ?? .fullWebArchive
        includeComments = try container.decodeIfPresent(Bool.self, forKey: .includeComments) ?? true
        maxCommentsPerStory = try container.decodeIfPresent(Int.self, forKey: .maxCommentsPerStory) ?? 10_000
        wifiOnly = try container.decodeIfPresent(Bool.self, forKey: .wifiOnly) ?? true
        chargingOnly = try container.decodeIfPresent(Bool.self, forKey: .chargingOnly) ?? false
        respectLowPowerMode = try container.decodeIfPresent(Bool.self, forKey: .respectLowPowerMode) ?? true
        respectLowDataMode = try container.decodeIfPresent(Bool.self, forKey: .respectLowDataMode) ?? true
        enablePredictivePrefetch = try container.decodeIfPresent(Bool.self, forKey: .enablePredictivePrefetch) ?? true
        stripTrackersBeforeArchive = try container.decodeIfPresent(Bool.self, forKey: .stripTrackersBeforeArchive) ?? true
        enableOnDeviceIntelligenceCleaning = try container.decodeIfPresent(Bool.self, forKey: .enableOnDeviceIntelligenceCleaning) ?? false
        enableIntelligenceImageFiltering = try container.decodeIfPresent(Bool.self, forKey: .enableIntelligenceImageFiltering) ?? true
        enableOfflineVideoDownloads = try container.decodeIfPresent(Bool.self, forKey: .enableOfflineVideoDownloads) ?? false
        maxVideoSizeMB = try container.decodeIfPresent(Int.self, forKey: .maxVideoSizeMB) ?? 25
        maxPDFSizeMB = try container.decodeIfPresent(Int.self, forKey: .maxPDFSizeMB) ?? 35
        maxStorageBudgetMB = try container.decodeIfPresent(Int.self, forKey: .maxStorageBudgetMB) ?? 500
        searchLookbackWindow = try container.decodeIfPresent(SearchLookbackWindow.self, forKey: .searchLookbackWindow) ?? .last24Hours
        hideReadStories = try container.decodeIfPresent(Bool.self, forKey: .hideReadStories) ?? false
        openLinksInAppReader = try container.decodeIfPresent(Bool.self, forKey: .openLinksInAppReader) ?? true
        mutedDomains = try container.decodeIfPresent([String].self, forKey: .mutedDomains) ?? []
    }

    public var maxStorageBytes: Int64 { Int64(maxStorageBudgetMB) * 1_024 * 1_024 }
    public var maxPDFBytes: Int64 { Int64(maxPDFSizeMB) * 1_024 * 1_024 }
    public var maxVideoBytes: Int64 { Int64(maxVideoSizeMB) * 1_024 * 1_024 }

    /// Formats the storage cap cleanly: `100 MB`…`900 MB`, rolling over to `1 GB`, `1.1 GB`, `1.2 GB`, etc.
    public static func formattedStorageCap(megabytes: Int) -> String {
        guard megabytes >= 1_000 else { return "\(megabytes) MB" }
        let tenths = megabytes / 100
        let wholeGB = tenths / 10
        let fracGB = tenths % 10
        return fracGB == 0 ? "\(wholeGB) GB" : "\(wholeGB).\(fracGB) GB"
    }
}
