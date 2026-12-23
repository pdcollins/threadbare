import Foundation
import GRDB

/// Stores large offline artifacts (.webarchive, .pdf, Reader HTML + local images)
/// outside SQLite and excludes them from iCloud Device Backup.
public actor ArchiveFileStore {
    private let rootURL: URL
    private let fileManager = FileManager.default

    public init(baseDirectory: URL) throws {
        self.rootURL = baseDirectory.appendingPathComponent("OfflineArchive", isDirectory: true)
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableRoot = rootURL
        try mutableRoot.setResourceValues(values)
    }

    public func storyDirectory(for storyID: Int) throws -> URL {
        let dir = rootURL.appendingPathComponent(String(storyID), isDirectory: true)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public func writeFile(_ data: Data, storyID: Int, filename: String) throws -> URL {
        let dir = try storyDirectory(for: storyID)
        let target = dir.appendingPathComponent(filename)
        try data.write(to: target, options: .atomic)
        return target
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
        guard let enumerator = fileManager.enumerator(
            at: rootURL,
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

    /// Removes all cached offline article files and resets non-bookmarked or all archive records.
    public func clearAllArchives(database: DatabaseManager, preserveBookmarked: Bool = false) async throws {
        if preserveBookmarked {
            let storyIDs: [Int] = try await database.dbPool.read { dbConn in
                let sql = """
                    SELECT a.storyID
                    FROM archives a
                    JOIN stories s ON s.id = a.storyID
                    WHERE s.isBookmarked = 0
                    """
                return try Int.fetchAll(dbConn, sql: sql)
            }
            for storyID in storyIDs {
                try removeArchive(for: storyID)
            }
            try await database.dbPool.write { dbConn in
                try dbConn.execute(sql: """
                    DELETE FROM archives
                    WHERE storyID IN (SELECT id FROM stories WHERE isBookmarked = 0)
                    """)
                try dbConn.execute(sql: """
                    UPDATE stories
                    SET offlineStatus = 'notDownloaded'
                    WHERE isBookmarked = 0
                    """)
            }
            return
        }

        let children = (try? fileManager.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)) ?? []
        for item in children {
            try fileManager.removeItem(at: item)
        }
        try await database.dbPool.write { dbConn in
            try dbConn.execute(sql: "DELETE FROM archives")
            try dbConn.execute(sql: "UPDATE stories SET offlineStatus = 'notDownloaded'")
        }
    }

    /// Enforces the user's configured storage cap by evicting least-recently-used
    /// non-bookmarked archives.
    public func enforceStorageBudget(maxBytes: Int64, database: DatabaseManager) async throws {
        var currentBytes = totalDiskUsageBytes()
        guard currentBytes > maxBytes else { return }

        let candidates: [(storyID: Int, byteSize: Int64)] = try await database.dbPool.read { dbConn in
            let sql = """
                SELECT a.storyID, a.byteSize
                FROM archives a
                JOIN stories s ON s.id = a.storyID
                WHERE s.isBookmarked = 0
                ORDER BY a.lastAccessedAt ASC
                """
            return try Row.fetchAll(dbConn, sql: sql).map { ($0["storyID"], $0["byteSize"]) }
        }

        for candidate in candidates {
            guard currentBytes > maxBytes else { break }
            try removeArchive(for: candidate.storyID)
            try await database.dbPool.write { dbConn in
                try dbConn.execute(sql: "DELETE FROM archives WHERE storyID = ?", arguments: [candidate.storyID])
                try dbConn.execute(
                    sql: "UPDATE stories SET offlineStatus = 'notDownloaded' WHERE id = ?",
                    arguments: [candidate.storyID]
                )
            }
            currentBytes -= candidate.byteSize
        }
    }
}
