import CloudKit
import Foundation
import HNCore

public struct LocalBackupBundle: Codable, Sendable {
    public let exportedAt: Date
    public let bookmarkedStoryIDs: [Int]
    public let readStoryIDs: [Int]
    public let highlights: [ReadingHighlight]
    public let mutedDomains: [String]

    public init(
        exportedAt: Date = .now,
        bookmarkedStoryIDs: [Int],
        readStoryIDs: [Int],
        highlights: [ReadingHighlight],
        mutedDomains: [String]
    ) {
        self.exportedAt = exportedAt
        self.bookmarkedStoryIDs = bookmarkedStoryIDs
        self.readStoryIDs = readStoryIDs
        self.highlights = highlights
        self.mutedDomains = mutedDomains
    }
}

public struct CloudMetadataSnapshot: Sendable {
    public let bookmarkedIDs: [Int]
    public let readStoryIDs: [Int]
    public let highlights: [ReadingHighlight]
    public let mutedDomains: [String]
    public let updatedAt: Date
}

/// Opt-in CloudKit Private Database sync for lightweight metadata only.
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
        mutedDomains: [String] = []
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
        let updatedAt = (record["updatedAt"] as? Date) ?? .distantPast
        return CloudMetadataSnapshot(
            bookmarkedIDs: bookmarkedIDs,
            readStoryIDs: readStoryIDs,
            highlights: highlights,
            mutedDomains: mutedDomains,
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
