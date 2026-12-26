import Foundation
import GRDB

/// Stores large offline artifacts (.webarchive, .pdf, Reader HTML + local images)
/// outside SQLite and excludes them from iCloud Device Backup.
public actor ArchiveFileStore {
    private let rootURL: URL
    private let fileManager = FileManager.default
    private var protectedStoryCounts: [Int: Int] = [:]
    private var isEnforcingStorageBudget = false

    public init(baseDirectory: URL) throws {
        self.rootURL = baseDirectory.appendingPathComponent("OfflineArchive", isDirectory: true)
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: rootURL.path
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableRoot = rootURL
        try mutableRoot.setResourceValues(values)
    }

    nonisolated public func storyDirectoryURL(for storyID: Int) -> URL {
        rootURL.appendingPathComponent(String(storyID), isDirectory: true)
    }

    public func storyDirectory(for storyID: Int) throws -> URL {
        let dir = rootURL.appendingPathComponent(String(storyID), isDirectory: true)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public func writeFile(_ data: Data, storyID: Int, filename: String) throws -> URL {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.contains("..") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let dir = try storyDirectory(for: storyID)
        let resolvedDir = dir.resolvingSymlinksInPath().standardized
        let dirPrefix = resolvedDir.path.hasSuffix("/") ? resolvedDir.path : resolvedDir.path + "/"
        let target = resolvedDir.appendingPathComponent(trimmed).standardized
        guard target.path.hasPrefix(dirPrefix) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let parentDir = target.deletingLastPathComponent().standardized
        if parentDir.path != resolvedDir.path {
            try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }
        try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return target
    }

    /// Renames a file inside a story's directory in O(1) on APFS without re-copying bytes.
    public func moveFile(storyID: Int, from sourceFilename: String, to destinationFilename: String) throws -> URL {
        let dir = try storyDirectory(for: storyID)
        let resolvedDir = dir.resolvingSymlinksInPath().standardized
        let dirPrefix = resolvedDir.path.hasSuffix("/") ? resolvedDir.path : resolvedDir.path + "/"
        let source = resolvedDir.appendingPathComponent(sourceFilename.trimmingCharacters(in: .whitespacesAndNewlines)).standardized
        let dest = resolvedDir.appendingPathComponent(destinationFilename.trimmingCharacters(in: .whitespacesAndNewlines)).standardized
        guard source.path.hasPrefix(dirPrefix), dest.path.hasPrefix(dirPrefix),
              source != dest, fileManager.fileExists(atPath: source.path) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        if fileManager.fileExists(atPath: dest.path) {
            try fileManager.removeItem(at: dest)
        }
        try fileManager.moveItem(at: source, to: dest)
        return dest
    }

    public func beginProtecting(storyID: Int) {
        protectedStoryCounts[storyID, default: 0] += 1
    }

    public func endProtecting(storyID: Int) {
        guard let current = protectedStoryCounts[storyID] else { return }
        if current <= 1 {
            protectedStoryCounts.removeValue(forKey: storyID)
        } else {
            protectedStoryCounts[storyID] = current - 1
        }
    }

    public func removeArchive(for storyID: Int) throws {
        let dir = rootURL.appendingPathComponent(String(storyID), isDirectory: true)
        if fileManager.fileExists(atPath: dir.path) {
            try fileManager.removeItem(at: dir)
        }
    }

    /// Returns all story IDs that have a downloaded `raw_manifest.json` waiting for offline processing.
    public func listStagedStoryIDs() -> [Int] {
        guard let folders = try? fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return folders.compactMap { folder in
            guard let id = Int(folder.lastPathComponent),
                  fileManager.fileExists(atPath: folder.appendingPathComponent("raw_manifest.json").path) else {
                return nil
            }
            return id
        }
    }

    public func totalDiskUsageBytes() -> Int64 {
        Self.computeDirectoryBytes(at: rootURL)
    }

    /// Scans archive disk usage on a detached utility thread so Settings never blocks
    /// behind active `writeFile` calls on the `ArchiveFileStore` actor during bulk downloads.
    nonisolated public func calculateDiskUsageBytes() async -> Int64 {
        let directory = rootURL
        return await Task.detached(priority: .utility) {
            Self.computeDirectoryBytes(at: directory)
        }.value
    }

    nonisolated private static func computeDirectoryBytes(at directory: URL) -> Int64 {
        let manager = FileManager.default
        guard let enumerator = manager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }

    /// Removes all cached offline article files, comments, and archive records.
    public func clearAllArchives(database: DatabaseManager, preserveBookmarked: Bool = false) async throws {
        let protectedIDs = Set(protectedStoryCounts.keys)
        if preserveBookmarked {
            let storyIDs: [Int] = try await database.dbPool.write { dbConn in
                let ids = try Int.fetchAll(dbConn, sql: """
                    SELECT id FROM stories
                    WHERE isBookmarked = 0
                      AND (offlineStatus != 'notDownloaded'
                           OR id IN (SELECT storyID FROM archives)
                           OR id IN (SELECT DISTINCT storyID FROM comments))
                    """).filter { !protectedIDs.contains($0) }
                guard !ids.isEmpty else { return [] }
                let placeholders = ids.map { _ in "?" }.joined(separator: ",")
                try dbConn.execute(sql: "DELETE FROM archives WHERE storyID IN (\(placeholders))", arguments: StatementArguments(ids))
                try dbConn.execute(sql: "DELETE FROM comments WHERE storyID IN (\(placeholders))", arguments: StatementArguments(ids))
                try dbConn.execute(
                    sql: "UPDATE stories SET offlineStatus = 'notDownloaded' WHERE id IN (\(placeholders))",
                    arguments: StatementArguments(ids)
                )
                return ids
            }
            for storyID in storyIDs {
                try? removeArchive(for: storyID)
            }
            try await purgeOrphanedDirectories(database: database)
            return
        }

        try await database.dbPool.write { dbConn in
            if protectedIDs.isEmpty {
                try dbConn.execute(sql: "DELETE FROM archives")
                try dbConn.execute(sql: "DELETE FROM comments")
                try dbConn.execute(sql: "UPDATE stories SET offlineStatus = 'notDownloaded'")
            } else {
                let ids = Array(protectedIDs)
                let placeholders = ids.map { _ in "?" }.joined(separator: ",")
                try dbConn.execute(sql: "DELETE FROM archives WHERE storyID NOT IN (\(placeholders))", arguments: StatementArguments(ids))
                try dbConn.execute(sql: "DELETE FROM comments WHERE storyID NOT IN (\(placeholders))", arguments: StatementArguments(ids))
                try dbConn.execute(
                    sql: "UPDATE stories SET offlineStatus = 'notDownloaded' WHERE id NOT IN (\(placeholders))",
                    arguments: StatementArguments(ids)
                )
            }
        }
        let children = (try? fileManager.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)) ?? []
        for item in children {
            if let storyID = Int(item.lastPathComponent), protectedStoryCounts[storyID] != nil {
                continue
            }
            try? fileManager.removeItem(at: item)
        }
    }

    /// Enforces the user's configured storage cap cleanly for daily readers:
    /// 1. Purges orphaned/incomplete folders on disk that have no `archives` row.
    /// 2. Evicts non-bookmarked archives in smart priority order:
    ///    off-feed & read → off-feed & unread → on-feed & read → on-feed & unread (oldest first).
    /// 3. Measures actual folder bytes on disk (including rendered HTML/images/WebArchives).
    /// 4. Prunes evicted stories' `comments` rows in SQLite so database size stays bounded.
    public func enforceStorageBudget(maxBytes: Int64, database: DatabaseManager) async throws {
        guard !isEnforcingStorageBudget else { return }
        isEnforcingStorageBudget = true
        defer { isEnforcingStorageBudget = false }

        try await purgeOrphanedDirectories(database: database)

        var currentBytes = await calculateDiskUsageBytes()
        guard currentBytes > maxBytes else { return }

        let candidateIDs: [Int] = try await database.dbPool.read { dbConn in
            let sql = """
                SELECT a.storyID
                FROM archives a
                JOIN stories s ON s.id = a.storyID
                WHERE s.isBookmarked = 0
                ORDER BY
                    CASE WHEN EXISTS (SELECT 1 FROM feed_entries fe WHERE fe.storyID = a.storyID) THEN 1 ELSE 0 END ASC,
                    s.isRead DESC,
                    a.lastAccessedAt ASC
                """
            return try Int.fetchAll(dbConn, sql: sql)
        }

        for storyID in candidateIDs {
            guard currentBytes > maxBytes else { break }
            guard protectedStoryCounts[storyID] == nil else { continue }
            let reclaimedBytes = directorySizeBytes(for: storyID)
            let evicted = try await database.dbPool.write { dbConn -> Bool in
                try dbConn.execute(
                    sql: "DELETE FROM archives WHERE storyID = ? AND storyID IN (SELECT id FROM stories WHERE isBookmarked = 0)",
                    arguments: [storyID]
                )
                guard dbConn.changesCount > 0 else { return false }
                try dbConn.execute(sql: "DELETE FROM comments WHERE storyID = ?", arguments: [storyID])
                try dbConn.execute(
                    sql: "UPDATE stories SET offlineStatus = 'notDownloaded' WHERE id = ?",
                    arguments: [storyID]
                )
                return true
            }
            if evicted {
                try? removeArchive(for: storyID)
                currentBytes = max(0, currentBytes - reclaimedBytes)
            }
        }
    }

    private func purgeOrphanedDirectories(database: DatabaseManager) async throws {
        guard let folders = try? fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let activeOrArchivedIDs: Set<Int> = try await database.dbPool.read { dbConn in
            let archived = try Int.fetchAll(dbConn, sql: "SELECT storyID FROM archives")
            let downloadingOrStaged = try Int.fetchAll(
                dbConn,
                sql: "SELECT id FROM stories WHERE offlineStatus IN ('downloading', 'stagedPendingProcessing')"
            )
            return Set(archived).union(downloadingOrStaged)
        }

        let staleCutoff = Date(timeIntervalSinceNow: -24 * 3_600)
        for folder in folders {
            guard let storyID = Int(folder.lastPathComponent),
                  !activeOrArchivedIDs.contains(storyID),
                  protectedStoryCounts[storyID] == nil else { continue }
            let manifestURL = folder.appendingPathComponent("raw_manifest.json")
            if fileManager.fileExists(atPath: manifestURL.path) {
                let modified = (try? manifestURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                if let modified, modified > staleCutoff {
                    continue
                }
            }
            try? fileManager.removeItem(at: folder)
        }
    }

    private func directorySizeBytes(for storyID: Int) -> Int64 {
        let dir = rootURL.appendingPathComponent(String(storyID), isDirectory: true)
        guard let enumerator = fileManager.enumerator(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            total += Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}
