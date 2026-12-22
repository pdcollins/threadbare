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

/// Opt-in CloudKit Private Database sync for lightweight metadata only.
/// Because records live strictly in the user's private iCloud database and are
/// never accessible to the developer, this preserves the App Store "Data Not Collected" label.
public actor PrivateCloudSyncManager {
    private let containerIdentifier: String
    private var isEnabled: Bool

    public init(containerIdentifier: String, isEnabled: Bool = false) {
        self.containerIdentifier = containerIdentifier
        self.isEnabled = isEnabled
    }

    public func setEnabled(_ enabled: Bool) {
        self.isEnabled = enabled
    }

    public func syncBookmarksAndHighlights(
        bookmarkedIDs: [Int],
        highlights: [ReadingHighlight]
    ) async throws {
        guard isEnabled else { return }
        let container = CKContainer(identifier: containerIdentifier)
        let privateDB = container.privateCloudDatabase

        let recordID = CKRecord.ID(recordName: "user-metadata-snapshot")
        let record = (try? await privateDB.record(for: recordID)) ?? CKRecord(recordType: "MetadataSnapshot", recordID: recordID)
        record["bookmarkedIDs"] = bookmarkedIDs as CKRecordValue
        record["highlightsJSON"] = try JSONEncoder().encode(highlights) as CKRecordValue
        record["updatedAt"] = Date.now as CKRecordValue
        _ = try await privateDB.save(record)
    }

    public func exportJSONBackup(_ bundle: LocalBackupBundle) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(bundle)
    }
}
