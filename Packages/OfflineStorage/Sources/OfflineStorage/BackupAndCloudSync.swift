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
        for (storyID, date) in other.unbookmarkedIDs {
            result.unbookmarkedIDs[storyID] = max(result.unbookmarkedIDs[storyID] ?? .distantPast, date)
        }
        for (storyID, date) in other.unreadIDs {
            result.unreadIDs[storyID] = max(result.unreadIDs[storyID] ?? .distantPast, date)
        }
        for (highlightID, date) in other.deletedHighlightIDs {
            result.deletedHighlightIDs[highlightID] = max(result.deletedHighlightIDs[highlightID] ?? .distantPast, date)
        }
        for (domain, date) in other.unmutedDomains {
            result.unmutedDomains[domain] = max(result.unmutedDomains[domain] ?? .distantPast, date)
        }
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

public struct CloudSnapshotFetch: Sendable {
    public let snapshot: CloudMetadataSnapshot?
    public let syncToken: UUID

    public init(snapshot: CloudMetadataSnapshot?, syncToken: UUID) {
        self.snapshot = snapshot
        self.syncToken = syncToken
    }
}

/// Ensures only one CloudKit sync runs at a time on a device.
/// Additional sync triggers arriving mid-flight coalesce into a single follow-up pass
/// that starts only after the active sync finishes.
@MainActor
public final class CloudSyncCoalescer {
    private var activeRunID: UUID?
    private var activeTask: Task<Void, Error>?
    private var followUpTask: Task<Void, Error>?

    public init() {}

    public func run(_ operation: @escaping @MainActor () async throws -> Void) async throws {
        if let existingFollowUp = followUpTask {
            return try await existingFollowUp.value
        }

        if let inFlight = activeTask {
            let followUp = Task { @MainActor [weak self] in
                _ = try? await inFlight.value
                guard let self else { return }
                self.followUpTask = nil
                try await self.runNow(operation)
            }
            followUpTask = followUp
            return try await followUp.value
        }

        try await runNow(operation)
    }

    private func runNow(_ operation: @escaping @MainActor () async throws -> Void) async throws {
        let runID = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.activeRunID == runID {
                    self?.activeRunID = nil
                    self?.activeTask = nil
                }
            }
            try await operation()
        }
        activeRunID = runID
        activeTask = task
        try await task.value
    }
}

/// Opt-in CloudKit Private Database sync for lightweight metadata and reading preferences.
/// Because records live strictly in the user's private iCloud database and are
/// never accessible to the developer, this preserves the App Store "Data Not Collected" label.
public actor PrivateCloudSyncManager {
    private struct CachedBaseRecord {
        let token: UUID
        let record: CKRecord?
    }

    private let containerIdentifier: String
    private var isEnabled: Bool
    private let snapshotRecordName = "user-metadata-snapshot"
    private var cachedBaseRecord: CachedBaseRecord?

    public init(containerIdentifier: String, isEnabled: Bool = false) {
        self.containerIdentifier = containerIdentifier
        self.isEnabled = isEnabled
    }

    public func setEnabled(_ enabled: Bool) {
        self.isEnabled = enabled
        if !enabled {
            cachedBaseRecord = nil
        }
    }

    public static func isRecordConflictError(_ error: any Error) -> Bool {
        guard let ckError = error as? CKError else { return false }
        if ckError.code == .serverRecordChanged {
            return true
        }
        if ckError.code == .partialFailure,
           let partialErrors = ckError.partialErrorsByItemID?.values {
            return partialErrors.contains { isRecordConflictError($0) }
        }
        return false
    }

    public static func withConflictRetry<T>(
        isolation: isolated (any Actor)? = #isolation,
        maxAttempts: Int = 3,
        retryDelay: (Int) async throws -> Void = { attempt in
            let baseMs = 250 * attempt
            let jitterMs = Int.random(in: 50...150)
            try await Task.sleep(nanoseconds: UInt64(baseMs + jitterMs) * 1_000_000)
        },
        operation: () async throws -> T
    ) async throws -> T {
        let attempts = max(1, maxAttempts)
        for attempt in 1...attempts {
            do {
                return try await operation()
            } catch {
                guard attempt < attempts, isRecordConflictError(error) else {
                    throw error
                }
                try await retryDelay(attempt)
            }
        }
        preconditionFailure("Unreachable")
    }

    private struct CloudSnapshotPayload: Codable {
        let bookmarkedIDs: [Int]
        let readStoryIDs: [Int]
        let highlights: [ReadingHighlight]
        let mutedDomains: [String]
        let externalLinks: [SyncedExternalLinkRecord]
        let tombstones: SyncTombstones
        let syncedSettingsJSON: Data?
        let settingsUpdatedAt: Date?
        let readStateResetAt: Date?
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
        readStateResetAt: Date? = nil,
        syncToken: UUID? = nil
    ) async throws {
        guard isEnabled else { return }
        let privateDB = CKContainer(identifier: containerIdentifier).privateCloudDatabase
        let recordID = CKRecord.ID(recordName: snapshotRecordName)
        let record = try await resolveRecordForPush(recordID: recordID, syncToken: syncToken, in: privateDB)

        let payload = CloudSnapshotPayload(
            bookmarkedIDs: bookmarkedIDs,
            readStoryIDs: readStoryIDs,
            highlights: highlights,
            mutedDomains: mutedDomains,
            externalLinks: externalLinks,
            tombstones: tombstones,
            syncedSettingsJSON: syncedSettingsJSON,
            settingsUpdatedAt: settingsUpdatedAt,
            readStateResetAt: readStateResetAt
        )
        let payloadData = try JSONEncoder().encode(payload)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("threadbare-cloud-\(UUID().uuidString).json")
        try payloadData.write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        record["payloadAsset"] = CKAsset(fileURL: tempURL)
        record["updatedAt"] = Date.now as CKRecordValue
        record["syncedSettingsJSON"] = syncedSettingsJSON as CKRecordValue?
        record["settingsUpdatedAt"] = settingsUpdatedAt as CKRecordValue?
        record["readStateResetAt"] = readStateResetAt as CKRecordValue?
        _ = try await privateDB.save(record)
    }

    public func fetchMetadataSnapshot() async throws -> CloudMetadataSnapshot? {
        try await fetchMetadataSnapshotForSync()?.snapshot
    }

    /// Fetches the current remote snapshot and retains the fetched `CKRecord` (with its
    /// `recordChangeTag`) under a one-time `syncToken` so the matching `pushMetadata` call
    /// avoids a redundant fetch and preserves optimistic locking across the fetch-merge-push cycle.
    public func fetchMetadataSnapshotForSync() async throws -> CloudSnapshotFetch? {
        guard isEnabled else { return nil }
        let privateDB = CKContainer(identifier: containerIdentifier).privateCloudDatabase
        let recordID = CKRecord.ID(recordName: snapshotRecordName)

        let record = try await fetchExistingRecordIfPresent(recordID: recordID, in: privateDB)
        let token = UUID()
        cachedBaseRecord = CachedBaseRecord(token: token, record: record)

        guard let record else {
            return CloudSnapshotFetch(snapshot: nil, syncToken: token)
        }
        let updatedAt = (record["updatedAt"] as? Date) ?? .distantPast
        if let asset = record["payloadAsset"] as? CKAsset,
           let fileURL = asset.fileURL,
           let data = try? Data(contentsOf: fileURL),
           let payload = try? JSONDecoder().decode(CloudSnapshotPayload.self, from: data) {
            let snapshot = CloudMetadataSnapshot(
                bookmarkedIDs: payload.bookmarkedIDs,
                readStoryIDs: payload.readStoryIDs,
                highlights: payload.highlights,
                mutedDomains: payload.mutedDomains,
                externalLinks: payload.externalLinks,
                tombstones: payload.tombstones,
                syncedSettingsJSON: payload.syncedSettingsJSON,
                settingsUpdatedAt: payload.settingsUpdatedAt,
                readStateResetAt: payload.readStateResetAt,
                updatedAt: updatedAt
            )
            return CloudSnapshotFetch(snapshot: snapshot, syncToken: token)
        }
        return CloudSnapshotFetch(snapshot: decodeLegacySnapshot(from: record, updatedAt: updatedAt), syncToken: token)
    }

    private func resolveRecordForPush(
        recordID: CKRecord.ID,
        syncToken: UUID?,
        in privateDB: CKDatabase
    ) async throws -> CKRecord {
        if let syncToken, let cached = cachedBaseRecord, cached.token == syncToken {
            cachedBaseRecord = nil
            return cached.record ?? CKRecord(recordType: "MetadataSnapshot", recordID: recordID)
        }
        cachedBaseRecord = nil
        return try await fetchExistingOrNewRecord(recordID: recordID, in: privateDB)
    }

    private func fetchExistingRecordIfPresent(recordID: CKRecord.ID, in privateDB: CKDatabase) async throws -> CKRecord? {
        do {
            return try await privateDB.record(for: recordID)
        } catch let ckError as CKError where ckError.code == .unknownItem {
            return nil
        }
    }

    private func fetchExistingOrNewRecord(recordID: CKRecord.ID, in privateDB: CKDatabase) async throws -> CKRecord {
        if let existing = try await fetchExistingRecordIfPresent(recordID: recordID, in: privateDB) {
            return existing
        }
        return CKRecord(recordType: "MetadataSnapshot", recordID: recordID)
    }

    private func decodeLegacySnapshot(from record: CKRecord, updatedAt: Date) -> CloudMetadataSnapshot {
        let bookmarkedIDs = (record["bookmarkedIDs"] as? [Int]) ?? []
        let readStoryIDs = (record["readStoryIDs"] as? [Int]) ?? []
        let mutedDomains = (record["mutedDomains"] as? [String]) ?? []
        let highlightsData = (record["highlightsJSON"] as? Data) ?? Data()
        let highlights = (try? JSONDecoder().decode([ReadingHighlight].self, from: highlightsData)) ?? []
        let externalLinksData = (record["externalLinksJSON"] as? Data) ?? Data()
        let externalLinks = (try? JSONDecoder().decode([SyncedExternalLinkRecord].self, from: externalLinksData)) ?? []
        let tombstonesData = (record["tombstonesJSON"] as? Data) ?? Data()
        let tombstones = (try? JSONDecoder().decode(SyncTombstones.self, from: tombstonesData)) ?? SyncTombstones()
        return CloudMetadataSnapshot(
            bookmarkedIDs: bookmarkedIDs,
            readStoryIDs: readStoryIDs,
            highlights: highlights,
            mutedDomains: mutedDomains,
            externalLinks: externalLinks,
            tombstones: tombstones,
            syncedSettingsJSON: record["syncedSettingsJSON"] as? Data,
            settingsUpdatedAt: record["settingsUpdatedAt"] as? Date,
            readStateResetAt: record["readStateResetAt"] as? Date,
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
