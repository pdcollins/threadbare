import CloudKit
import Foundation
import HNCore

public struct SyncedExternalLinkRecord: Codable, Sendable, Equatable {
    public let storyID: Int
    public let url: URL
    public let title: String
    public let isBookmarked: Bool
    public let isSavedExternal: Bool

    public init(storyID: Int, url: URL, title: String, isBookmarked: Bool, isSavedExternal: Bool) {
        self.storyID = storyID
        self.url = url
        self.title = title
        self.isBookmarked = isBookmarked
        self.isSavedExternal = isSavedExternal
    }
}

public struct LocalBackupBundle: Codable, Sendable {
    public let exportedAt: Date
    public let bookmarkedStoryIDs: [Int]
    public let readStoryIDs: [Int]
    public let highlights: [ReadingHighlight]
    public let mutedDomains: [String]
    public let externalLinks: [SyncedExternalLinkRecord]?
    public let syncedSettingsJSON: Data?
    public let settingsUpdatedAt: Date?

    public init(
        exportedAt: Date = .now,
        bookmarkedStoryIDs: [Int],
        readStoryIDs: [Int],
        highlights: [ReadingHighlight],
        mutedDomains: [String],
        externalLinks: [SyncedExternalLinkRecord]? = nil,
        syncedSettingsJSON: Data? = nil,
        settingsUpdatedAt: Date? = nil
    ) {
        self.exportedAt = exportedAt
        self.bookmarkedStoryIDs = bookmarkedStoryIDs
        self.readStoryIDs = readStoryIDs
        self.highlights = highlights
        self.mutedDomains = mutedDomains
        self.externalLinks = externalLinks
        self.syncedSettingsJSON = syncedSettingsJSON
        self.settingsUpdatedAt = settingsUpdatedAt
    }
}

public struct SyncTombstones: Codable, Sendable, Equatable {
    public var unbookmarkedIDs: [Int: Date]
    public var unreadIDs: [Int: Date]
    public var deletedHighlightIDs: [String: Date]
    public var unmutedDomains: [String: Date]

    public init(
        unbookmarkedIDs: [Int: Date] = [:],
        unreadIDs: [Int: Date] = [:],
        deletedHighlightIDs: [String: Date] = [:],
        unmutedDomains: [String: Date] = [:]
    ) {
        self.unbookmarkedIDs = unbookmarkedIDs
        self.unreadIDs = unreadIDs
        self.deletedHighlightIDs = deletedHighlightIDs
        self.unmutedDomains = unmutedDomains
    }

    public mutating func prune(olderThan cutoff: Date) {
        unbookmarkedIDs = unbookmarkedIDs.filter { $0.value >= cutoff }
        unreadIDs = unreadIDs.filter { $0.value >= cutoff }
        deletedHighlightIDs = deletedHighlightIDs.filter { $0.value >= cutoff }
        unmutedDomains = unmutedDomains.filter { $0.value >= cutoff }
    }

    public func merged(with other: SyncTombstones) -> SyncTombstones {
        var result = self
        for (k, v) in other.unbookmarkedIDs { result.unbookmarkedIDs[k] = max(result.unbookmarkedIDs[k] ?? .distantPast, v) }
        for (k, v) in other.unreadIDs { result.unreadIDs[k] = max(result.unreadIDs[k] ?? .distantPast, v) }
        for (k, v) in other.deletedHighlightIDs { result.deletedHighlightIDs[k] = max(result.deletedHighlightIDs[k] ?? .distantPast, v) }
        for (k, v) in other.unmutedDomains { result.unmutedDomains[k] = max(result.unmutedDomains[k] ?? .distantPast, v) }
        return result
    }
}

public struct CloudMetadataSnapshot: Sendable {
    public let bookmarkedIDs: [Int]
    public let readStoryIDs: [Int]
    public let highlights: [ReadingHighlight]
    public let mutedDomains: [String]
    public let externalLinks: [SyncedExternalLinkRecord]
    public let tombstones: SyncTombstones
    public let syncedSettingsJSON: Data?
    public let settingsUpdatedAt: Date?
    public let readStateResetAt: Date?
    public let updatedAt: Date
}

/// Opt-in CloudKit Private Database sync for lightweight metadata and reading preferences.
/// Because records live strictly in the user's private iCloud database and are
/// never accessible to the developer, this preserves the App Store "Data Not Collected" label.
public actor PrivateCloudSyncManager {
    private let containerIdentifier: String
    private var isEnabled: Bool
    private let snapshotRecordName = "user-metadata-snapshot"

    public init(containerIdentifier: String, isEnabled: Bool = false) {
        self.containerIdentifier = containerIdentifier
        self.isEnabled = isEnabled
    }

    public func setEnabled(_ enabled: Bool) {
        self.isEnabled = enabled
    }

    public func pushMetadata(
        bookmarkedIDs: [Int],
        readStoryIDs: [Int] = [],
        highlights: [ReadingHighlight],
        mutedDomains: [String] = [],
        externalLinks: [SyncedExternalLinkRecord] = [],
        tombstones: SyncTombstones = SyncTombstones(),
        syncedSettingsJSON: Data? = nil,
        settingsUpdatedAt: Date? = nil,
        readStateResetAt: Date? = nil
    ) async throws {
        guard isEnabled else { return }
        let container = CKContainer(identifier: containerIdentifier)
        let privateDB = container.privateCloudDatabase

        let recordID = CKRecord.ID(recordName: snapshotRecordName)
        let record = (try? await privateDB.record(for: recordID)) ?? CKRecord(recordType: "MetadataSnapshot", recordID: recordID)
        record["bookmarkedIDs"] = bookmarkedIDs as CKRecordValue
        record["readStoryIDs"] = readStoryIDs as CKRecordValue
        record["mutedDomains"] = mutedDomains as CKRecordValue
        record["highlightsJSON"] = try JSONEncoder().encode(highlights) as CKRecordValue
        record["externalLinksJSON"] = try JSONEncoder().encode(externalLinks) as CKRecordValue
        record["tombstonesJSON"] = try JSONEncoder().encode(tombstones) as CKRecordValue
        if let syncedSettingsJSON {
            record["syncedSettingsJSON"] = syncedSettingsJSON as CKRecordValue
        }
        if let settingsUpdatedAt {
            record["settingsUpdatedAt"] = settingsUpdatedAt as CKRecordValue
        }
        if let readStateResetAt {
            record["readStateResetAt"] = readStateResetAt as CKRecordValue
        }
        record["updatedAt"] = Date.now as CKRecordValue
        _ = try await privateDB.save(record)
    }

    public func fetchMetadataSnapshot() async throws -> CloudMetadataSnapshot? {
        guard isEnabled else { return nil }
        let container = CKContainer(identifier: containerIdentifier)
        let privateDB = container.privateCloudDatabase
        let recordID = CKRecord.ID(recordName: snapshotRecordName)

        guard let record = try? await privateDB.record(for: recordID) else { return nil }
        let bookmarkedIDs = (record["bookmarkedIDs"] as? [Int]) ?? []
        let readStoryIDs = (record["readStoryIDs"] as? [Int]) ?? []
        let mutedDomains = (record["mutedDomains"] as? [String]) ?? []
        let highlightsData = (record["highlightsJSON"] as? Data) ?? Data()
        let highlights = (try? JSONDecoder().decode([ReadingHighlight].self, from: highlightsData)) ?? []
        let externalLinksData = (record["externalLinksJSON"] as? Data) ?? Data()
        let externalLinks = (try? JSONDecoder().decode([SyncedExternalLinkRecord].self, from: externalLinksData)) ?? []
        let tombstonesData = (record["tombstonesJSON"] as? Data) ?? Data()
        let tombstones = (try? JSONDecoder().decode(SyncTombstones.self, from: tombstonesData)) ?? SyncTombstones()
        let syncedSettingsJSON = record["syncedSettingsJSON"] as? Data
        let settingsUpdatedAt = record["settingsUpdatedAt"] as? Date
        let readStateResetAt = record["readStateResetAt"] as? Date
        let updatedAt = (record["updatedAt"] as? Date) ?? .distantPast
        return CloudMetadataSnapshot(
            bookmarkedIDs: bookmarkedIDs,
            readStoryIDs: readStoryIDs,
            highlights: highlights,
            mutedDomains: mutedDomains,
            externalLinks: externalLinks,
            tombstones: tombstones,
            syncedSettingsJSON: syncedSettingsJSON,
            settingsUpdatedAt: settingsUpdatedAt,
            readStateResetAt: readStateResetAt,
            updatedAt: updatedAt
        )
    }

    public func exportJSONBackup(_ bundle: LocalBackupBundle) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(bundle)
    }

    public func importJSONBackup(from data: Data) throws -> LocalBackupBundle {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(LocalBackupBundle.self, from: data)
    }
}
