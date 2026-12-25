import Foundation
import GRDB
import HNCore

public extension StoryRepository {
    /// Applies restored bookmarks, read flags, and highlights from a local JSON backup
    /// or CloudKit Private Database merge without disturbing local offline archives.
    /// Inserts minimal placeholder story rows when restoring onto a fresh device so
    /// SQLite foreign-key constraints never fail.
    func applyRestoredMetadata(
        bookmarkedStoryIDs: [Int],
        readStoryIDs: [Int],
        highlights: [ReadingHighlight],
        externalLinks: [SyncedExternalLinkRecord] = [],
        replaceReadState: Bool = false
    ) async throws {
        let externalByID = Dictionary(externalLinks.map { ($0.storyID, $0) }, uniquingKeysWith: { _, latest in latest })
        let referencedIDs = Set(bookmarkedStoryIDs)
            .union(readStoryIDs)
            .union(highlights.map(\.storyID))
            .union(externalByID.keys)

        try await database.dbPool.write { dbConn in
            try Self.upsertRestoredPlaceholders(referencedIDs: referencedIDs, externalByID: externalByID, in: dbConn)
            if replaceReadState {
                try dbConn.execute(
                    sql: "UPDATE stories SET isRead = 0, readingProgress = 0.0, lastPDFPage = NULL WHERE isRead = 1 OR readingProgress > 0 OR lastPDFPage IS NOT NULL"
                )
            }
            for highlight in highlights {
                try dbConn.execute(
                    sql: """
                    INSERT OR REPLACE INTO highlights (id, storyID, quotedText, note, createdAt)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                    arguments: [
                        highlight.id.uuidString, highlight.storyID,
                        highlight.quotedText, highlight.note, highlight.createdAt
                    ]
                )
            }
            for storyID in bookmarkedStoryIDs {
                try dbConn.execute(sql: "UPDATE stories SET isBookmarked = 1 WHERE id = ?", arguments: [storyID])
            }
            for storyID in readStoryIDs {
                try dbConn.execute(sql: "UPDATE stories SET isRead = 1 WHERE id = ?", arguments: [storyID])
            }
        }
    }

    private static func upsertRestoredPlaceholders(
        referencedIDs: Set<Int>,
        externalByID: [Int: SyncedExternalLinkRecord],
        in dbConn: Database
    ) throws {
        for storyID in referencedIDs {
            if let ext = externalByID[storyID] {
                try dbConn.execute(
                    sql: """
                    INSERT INTO stories (id, title, url, author, createdAt, isBookmarked, isSavedExternal)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        title = CASE WHEN stories.title LIKE 'Hacker News%' THEN excluded.title ELSE stories.title END,
                        url = COALESCE(stories.url, excluded.url),
                        isSavedExternal = MAX(stories.isSavedExternal, excluded.isSavedExternal)
                    """,
                    arguments: [
                        ext.storyID, ext.title, ext.url.absoluteString,
                        ext.url.host ?? "Saved Link", Date.now,
                        ext.isBookmarked, ext.isSavedExternal
                    ]
                )
            } else {
                try dbConn.execute(
                    sql: "INSERT OR IGNORE INTO stories (id, title, author, createdAt) VALUES (?, ?, ?, ?)",
                    arguments: [storyID, "Hacker News Post #\(storyID)", "[restored]", Date.now]
                )
            }
        }
    }

    func setBookmark(storyID: Int, isBookmarked: Bool) async throws {
        try await updateBookmarkFlag(storyID: storyID, isBookmarked: isBookmarked)
    }

    // MARK: - Reading Progress & PDF Page

    func saveReadingProgress(_ progress: Double, for storyID: Int) async throws {
        let clamped = min(1.0, max(0.0, progress))
        try await database.dbPool.write { dbConn in
            try dbConn.execute(
                sql: "UPDATE stories SET readingProgress = ? WHERE id = ?",
                arguments: [clamped, storyID]
            )
        }
    }

    nonisolated func fetchReadingProgressSync(for storyID: Int) -> Double {
        (try? database.dbPool.read { dbConn in
            try Double.fetchOne(
                dbConn,
                sql: "SELECT readingProgress FROM stories WHERE id = ?",
                arguments: [storyID]
            )
        }) ?? 0.0
    }

    func savePDFPage(_ page: Int, for storyID: Int) async throws {
        guard page >= 1 else { return }
        try await database.dbPool.write { dbConn in
            try dbConn.execute(
                sql: "UPDATE stories SET lastPDFPage = ? WHERE id = ?",
                arguments: [page, storyID]
            )
        }
    }

    nonisolated func fetchPDFPageSync(for storyID: Int) -> Int? {
        try? database.dbPool.read { dbConn in
            try Int.fetchOne(
                dbConn,
                sql: "SELECT lastPDFPage FROM stories WHERE id = ?",
                arguments: [storyID]
            )
        }
    }

    // MARK: - Maintenance & Batch Archive Cleanup

    /// Removes local offline files and `archives` rows for downloaded stories in `ids`, skipping any not downloaded.
    @discardableResult
    func deleteLocalArchives(forStoryIDs ids: [Int], fileStore: ArchiveFileStore) async throws -> Int {
        guard !ids.isEmpty else { return 0 }
        let downloadedIDs: [Int] = try await database.dbPool.read { dbConn in
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            return try Int.fetchAll(
                dbConn,
                sql: """
                    SELECT id FROM stories
                    WHERE id IN (\(placeholders))
                      AND offlineStatus IN ('stagedPendingProcessing', 'readerCached', 'webArchiveCached', 'webArchiveOnly', 'pdfCached', 'commentsOnlyPaywalled')
                    """,
                arguments: StatementArguments(ids)
            )
        }
        guard !downloadedIDs.isEmpty else { return 0 }
        for storyID in downloadedIDs {
            try? await fileStore.removeArchive(for: storyID)
        }
        try await database.dbPool.write { dbConn in
            let placeholders = downloadedIDs.map { _ in "?" }.joined(separator: ",")
            try dbConn.execute(sql: "DELETE FROM archives WHERE storyID IN (\(placeholders))", arguments: StatementArguments(downloadedIDs))
            try dbConn.execute(sql: "DELETE FROM comments WHERE storyID IN (\(placeholders))", arguments: StatementArguments(downloadedIDs))
            try dbConn.execute(
                sql: "UPDATE stories SET offlineStatus = 'notDownloaded', isSavedExternal = 0 WHERE id IN (\(placeholders))",
                arguments: StatementArguments(downloadedIDs)
            )
        }
        return downloadedIDs.count
    }

    /// Updates `offlineStatus` ONLY when no archive row already exists for `storyID`.
    /// If an archive row already exists (e.g. another concurrent task finished archiving first),
    /// heals `stories.offlineStatus` to match that archive and returns the preserved status.
    @discardableResult
    func updateOfflineStatusIfUnarchived(storyID: Int, status: OfflineStatus) async throws -> OfflineStatus {
        try await database.dbPool.write { dbConn in
            if let row = try Row.fetchOne(
                dbConn,
                sql: "SELECT readerHTMLPath, webArchivePath, pdfPath FROM archives WHERE storyID = ?",
                arguments: [storyID]
            ) {
                let preserved = Self.resolvedArchiveStatus(
                    pdfPath: row["pdfPath"],
                    readerHTMLPath: row["readerHTMLPath"],
                    webArchivePath: row["webArchivePath"]
                )
                try dbConn.execute(
                    sql: "UPDATE stories SET offlineStatus = ? WHERE id = ?",
                    arguments: [preserved.rawValue, storyID]
                )
                return preserved
            }
            try dbConn.execute(
                sql: "UPDATE stories SET offlineStatus = ? WHERE id = ?",
                arguments: [status.rawValue, storyID]
            )
            return status
        }
    }

    static func resolvedArchiveStatus(
        pdfPath: String?,
        readerHTMLPath: String?,
        webArchivePath: String?
    ) -> OfflineStatus {
        if pdfPath != nil {
            return .pdfCached
        } else if readerHTMLPath != nil {
            return webArchivePath != nil ? .webArchiveCached : .readerCached
        } else if webArchivePath != nil {
            return .webArchiveOnly
        }
        return .readerCached
    }

    /// Clears any stale `.downloading` rows left behind after a crash or cancelled sync,
    /// promoting any row that already has a staged `raw_manifest.json` on disk to `.stagedPendingProcessing`
    /// and healing any story that already has a valid row in `archives` back to its true archived status.
    func repairStaleDownloadingStatuses(fileStore: ArchiveFileStore) async throws {
        let stagedIDs = Set(await fileStore.listStagedStoryIDs())
        try await database.dbPool.write { dbConn in
            let archivedRows = try Row.fetchAll(
                dbConn,
                sql: "SELECT storyID, readerHTMLPath, webArchivePath, pdfPath FROM archives"
            )
            var archivedStatusByID: [Int: OfflineStatus] = [:]
            for row in archivedRows {
                let id: Int = row["storyID"]
                archivedStatusByID[id] = Self.resolvedArchiveStatus(
                    pdfPath: row["pdfPath"],
                    readerHTMLPath: row["readerHTMLPath"],
                    webArchivePath: row["webArchivePath"]
                )
            }

            let staleIDs = try Int.fetchAll(dbConn, sql: "SELECT id FROM stories WHERE offlineStatus = 'downloading'")
            for id in staleIDs {
                let nextStatus: OfflineStatus = archivedStatusByID[id]
                    ?? (stagedIDs.contains(id) ? .stagedPendingProcessing : .notDownloaded)
                try dbConn.execute(sql: "UPDATE stories SET offlineStatus = ? WHERE id = ?", arguments: [nextStatus.rawValue, id])
            }
            for id in stagedIDs where archivedStatusByID[id] == nil {
                try dbConn.execute(
                    sql: "UPDATE stories SET offlineStatus = 'stagedPendingProcessing' WHERE id = ? AND offlineStatus IN ('notDownloaded', 'failed')",
                    arguments: [id]
                )
            }
            // Heal any story whose status drifted to failed/unarchived despite having a readable archive row.
            for (id, expectedStatus) in archivedStatusByID where expectedStatus != .webArchiveOnly {
                try dbConn.execute(
                    sql: """
                        UPDATE stories
                        SET offlineStatus = ?
                        WHERE id = ?
                          AND offlineStatus IN ('notDownloaded', 'failed', 'commentsOnlyPaywalled', 'webArchiveOnly')
                        """,
                    arguments: [expectedStatus.rawValue, id]
                )
            }
        }
    }

    /// Clears any stale `.downloading` rows left behind after a crash or cancelled sync.
    func resetStaleDownloadingStatuses() async throws {
        try await database.dbPool.write { dbConn in
            try dbConn.execute(sql: "UPDATE stories SET offlineStatus = 'notDownloaded' WHERE offlineStatus = 'downloading'")
        }
    }

    /// Orders staged story IDs for offline processing by user priority:
    /// bookmarked stories first, primary stories before synthetic embedded links, then feed rank order.
    func fetchStagedProcessingOrder(for storyIDs: [Int]) async -> [Int] {
        guard storyIDs.count > 1 else { return storyIDs }
        let orderedKnown: [Int] = (try? await database.dbPool.read { dbConn in
            let placeholders = storyIDs.map { _ in "?" }.joined(separator: ",")
            let sql = """
                SELECT s.id
                FROM stories s
                WHERE s.id IN (\(placeholders))
                ORDER BY
                    s.isBookmarked DESC,
                    CASE WHEN s.id >= 100000000 AND s.isSavedExternal = 0 THEN 1 ELSE 0 END ASC,
                    COALESCE((SELECT MIN(fe.rank) FROM feed_entries fe WHERE fe.storyID = s.id), 999999) ASC,
                    s.createdAt DESC
                """
            return try Int.fetchAll(dbConn, sql: sql, arguments: StatementArguments(storyIDs))
        }) ?? []
        let knownSet = Set(orderedKnown)
        let trailingUnknown = storyIDs.filter { !knownSet.contains($0) }
        return orderedKnown + trailingUnknown
    }

    func fetchEstimatedReadingMinutes(storyIDs: [Int]) async throws -> [Int: Int] {
        guard !storyIDs.isEmpty else { return [:] }
        return try await database.dbPool.read { dbConn in
            let placeholders = storyIDs.map { _ in "?" }.joined(separator: ",")
            let rows = try Row.fetchAll(
                dbConn,
                sql: "SELECT storyID, estimatedReadingMinutes FROM archives WHERE storyID IN (\(placeholders))",
                arguments: StatementArguments(storyIDs)
            )
            var result: [Int: Int] = [:]
            for row in rows {
                let storyID: Int = row["storyID"]
                let minutes: Int = row["estimatedReadingMinutes"]
                result[storyID] = minutes
            }
            return result
        }
    }

    /// Cleans up partial files and resets ONLY incomplete stories from the cancelled batch back to `.notDownloaded`.
    /// Completed stories (`.readerCached`, `.webArchiveCached`, `.webArchiveOnly`, `.pdfCached`,
    /// `.commentsOnlyPaywalled`, or any row present in `archives`) are NEVER removed or reset.
    /// When `preserveStaged` is `true` (cancelling during Phase 1 download), stories that already
    /// finished downloading a valid `raw_manifest.json` are also preserved so completed downloads aren't lost.
    @discardableResult
    func cleanupCancelledBatchDownloads(
        storyIDs: Set<Int>,
        fileStore: ArchiveFileStore,
        preserveStaged: Bool = false
    ) async throws -> [Int] {
        let stagedOnDisk = Set(await fileStore.listStagedStoryIDs())
        let (incompleteIDs, promoteToStagedIDs) = try await classifyCancelledBatchStories(
            storyIDs: storyIDs,
            stagedOnDisk: stagedOnDisk,
            preserveStaged: preserveStaged
        )
        for storyID in incompleteIDs {
            try? await fileStore.removeArchive(for: storyID)
        }
        guard !incompleteIDs.isEmpty || !promoteToStagedIDs.isEmpty else { return [] }

        try await database.dbPool.write { dbConn in
            if !promoteToStagedIDs.isEmpty {
                let placeholders = promoteToStagedIDs.map { _ in "?" }.joined(separator: ",")
                try dbConn.execute(
                    sql: "UPDATE stories SET offlineStatus = 'stagedPendingProcessing' WHERE id IN (\(placeholders))",
                    arguments: StatementArguments(promoteToStagedIDs)
                )
            }
            if !incompleteIDs.isEmpty {
                let placeholders = incompleteIDs.map { _ in "?" }.joined(separator: ",")
                try dbConn.execute(
                    sql: "DELETE FROM comments WHERE storyID IN (\(placeholders))",
                    arguments: StatementArguments(incompleteIDs)
                )
                try dbConn.execute(
                    sql: "UPDATE stories SET offlineStatus = 'notDownloaded' WHERE id IN (\(placeholders))",
                    arguments: StatementArguments(incompleteIDs)
                )
            }
        }
        return incompleteIDs
    }

    private func classifyCancelledBatchStories(
        storyIDs: Set<Int>,
        stagedOnDisk: Set<Int>,
        preserveStaged: Bool
    ) async throws -> (incomplete: [Int], promoteToStaged: [Int]) {
        try await database.dbPool.read { dbConn in
            var targetIDs = Set(
                try Int.fetchAll(dbConn, sql: "SELECT id FROM stories WHERE offlineStatus = 'downloading'")
            )
            targetIDs.formUnion(storyIDs)
            guard !targetIDs.isEmpty else { return ([], []) }

            let idList = Array(targetIDs)
            let placeholders = idList.map { _ in "?" }.joined(separator: ",")
            let archivedIDs = Set(try Int.fetchAll(
                dbConn,
                sql: "SELECT storyID FROM archives WHERE storyID IN (\(placeholders))",
                arguments: StatementArguments(idList)
            ))
            let completedStatusIDs = Set(try Int.fetchAll(
                dbConn,
                sql: """
                    SELECT id FROM stories
                    WHERE id IN (\(placeholders))
                      AND offlineStatus IN ('readerCached', 'webArchiveCached', 'webArchiveOnly', 'pdfCached', 'commentsOnlyPaywalled')
                    """,
                arguments: StatementArguments(idList)
            ))
            let completed = archivedIDs.union(completedStatusIDs)

            var toClean: [Int] = []
            var toPromote: [Int] = []
            for id in idList where !completed.contains(id) {
                if preserveStaged && stagedOnDisk.contains(id) { toPromote.append(id) } else { toClean.append(id) }
            }
            return (toClean, toPromote)
        }
    }
}
