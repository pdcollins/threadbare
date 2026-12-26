import Foundation
import GRDB
import HNCore

public extension StoryRepository {
    // MARK: - Comments & Collapsed State

    func saveComments(_ comments: [Comment], for storyID: Int) async throws {
        try await database.dbPool.write { dbConn in
            try dbConn.execute(sql: "DELETE FROM comments WHERE storyID = ?", arguments: [storyID])
            for comment in comments {
                try dbConn.execute(
                    sql: """
                    INSERT OR REPLACE INTO comments (id, storyID, parentID, author, textHTML, createdAt, depth, sortOrder, isDeleted)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [
                        comment.id, comment.storyID, comment.parentID, comment.author,
                        comment.textHTML, comment.createdAt, comment.depth, comment.sortOrder, comment.isDeleted
                    ]
                )
            }
            try dbConn.execute(
                sql: "UPDATE stories SET lastKnownCommentCount = ? WHERE id = ?",
                arguments: [comments.count, storyID]
            )
        }
    }

    nonisolated func fetchCommentsSync(for storyID: Int) -> [Comment] {
        (try? database.dbPool.read { dbConn in
            let rows = try Row.fetchAll(
                dbConn,
                sql: "SELECT * FROM comments WHERE storyID = ? ORDER BY sortOrder ASC",
                arguments: [storyID]
            )
            return rows.map { row in
                Comment(
                    id: row["id"],
                    storyID: row["storyID"],
                    parentID: row["parentID"],
                    author: row["author"],
                    textHTML: row["textHTML"],
                    createdAt: row["createdAt"],
                    depth: row["depth"],
                    sortOrder: row["sortOrder"],
                    isDeleted: row["isDeleted"]
                )
            }
        }) ?? []
    }

    func fetchComments(for storyID: Int) async throws -> [Comment] {
        try await database.dbPool.read { dbConn in
            let rows = try Row.fetchAll(
                dbConn,
                sql: "SELECT * FROM comments WHERE storyID = ? ORDER BY sortOrder ASC",
                arguments: [storyID]
            )
            return rows.map { row in
                Comment(
                    id: row["id"],
                    storyID: row["storyID"],
                    parentID: row["parentID"],
                    author: row["author"],
                    textHTML: row["textHTML"],
                    createdAt: row["createdAt"],
                    depth: row["depth"],
                    sortOrder: row["sortOrder"],
                    isDeleted: row["isDeleted"]
                )
            }
        }
    }

    func saveCollapsedCommentIDs(_ ids: Set<Int>, for storyID: Int) async throws {
        let encoded = try JSONEncoder().encode(Array(ids))
        let json = String(bytes: encoded, encoding: .utf8) ?? "[]"
        try await database.dbPool.write { dbConn in
            try dbConn.execute(
                sql: "UPDATE stories SET collapsedCommentIDsJSON = ? WHERE id = ?",
                arguments: [json, storyID]
            )
        }
    }

    func fetchCollapsedCommentIDs(for storyID: Int) async throws -> Set<Int> {
        try await database.dbPool.read { dbConn in
            guard let json = try String.fetchOne(
                dbConn,
                sql: "SELECT collapsedCommentIDsJSON FROM stories WHERE id = ?",
                arguments: [storyID]
            ), let decoded = try? JSONDecoder().decode([Int].self, from: Data(json.utf8)) else {
                return []
            }
            return Set(decoded)
        }
    }

    // MARK: - Archives

    /// Returns the total number of primary stories (excluding non-saved embedded link stubs)
    /// currently stored offline in SQLite.
    func fetchOfflineReadyStoryCount() async -> Int {
        (try? await database.dbPool.read { dbConn in
            try Int.fetchOne(
                dbConn,
                sql: """
                    SELECT COUNT(*) FROM stories
                    WHERE offlineStatus IN ('stagedPendingProcessing', 'readerCached', 'webArchiveCached', 'webArchiveOnly', 'pdfCached', 'commentsOnlyPaywalled')
                      AND (id < 100000000 OR isSavedExternal = 1)
                    """
            )
        }) ?? 0
    }

    func saveArchive(_ archive: ArchivedArticle, status: OfflineStatus) async throws {
        try await database.dbPool.write { dbConn in
            try Self.upsertArchiveRow(archive, status: status, in: dbConn)
        }
    }

    /// Persists an archived embedded link (from an HN post's text body) with a non-feed stub
    /// row in `stories` in a single atomic SQLite transaction so it satisfies foreign keys,
    /// participates in FTS5 search & LRU eviction, and never pollutes the main HN feeds.
    func saveEmbeddedLinkArchive(
        syntheticID: Int,
        url: URL,
        archive: ArchivedArticle,
        status: OfflineStatus
    ) async throws {
        try await database.dbPool.write { dbConn in
            try dbConn.execute(
                sql: """
                INSERT OR IGNORE INTO stories (id, title, url, author, createdAt, feedTypesJSON, offlineStatus)
                VALUES (?, ?, ?, ?, ?, '[]', ?)
                """,
                arguments: [
                    syntheticID, archive.extractedTitle, url.absoluteString,
                    url.host ?? "Linked Article", Date.now, status.rawValue
                ]
            )
            try Self.upsertArchiveRow(archive, status: status, in: dbConn)
        }
    }

    /// Upgrades an existing archived story in place once a deferred `.webarchive` capture completes.
    func upgradeArchiveWebArchive(
        storyID: Int,
        webArchivePath: String,
        byteSizeDelta: Int64,
        status: OfflineStatus
    ) async throws {
        try await database.dbPool.write { dbConn in
            try dbConn.execute(
                sql: """
                UPDATE archives
                SET webArchivePath = ?,
                    byteSize = MAX(0, byteSize + ?)
                WHERE storyID = ?
                """,
                arguments: [webArchivePath, byteSizeDelta, storyID]
            )
            if dbConn.changesCount > 0 {
                try dbConn.execute(
                    sql: "UPDATE stories SET offlineStatus = ? WHERE id = ?",
                    arguments: [status.rawValue, storyID]
                )
            }
        }
    }

    private static func upsertArchiveRow(
        _ archive: ArchivedArticle,
        status: OfflineStatus,
        in dbConn: Database
    ) throws {
        try dbConn.execute(
            sql: """
            INSERT INTO archives (
                storyID, sourceURL, extractedTitle, byline, excerpt,
                readerHTMLPath, webArchivePath, pdfPath, plainText,
                estimatedReadingMinutes, byteSize, archivedAt, lastAccessedAt
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(storyID) DO UPDATE SET
                sourceURL = excluded.sourceURL,
                extractedTitle = excluded.extractedTitle,
                byline = excluded.byline,
                excerpt = excluded.excerpt,
                readerHTMLPath = excluded.readerHTMLPath,
                webArchivePath = excluded.webArchivePath,
                pdfPath = excluded.pdfPath,
                plainText = excluded.plainText,
                estimatedReadingMinutes = excluded.estimatedReadingMinutes,
                byteSize = excluded.byteSize,
                archivedAt = excluded.archivedAt,
                lastAccessedAt = excluded.lastAccessedAt
            """,
            arguments: [
                archive.storyID, archive.sourceURL.absoluteString, archive.extractedTitle,
                archive.byline, archive.excerpt, archive.readerHTMLPath, archive.webArchivePath,
                archive.pdfPath, archive.plainText, archive.estimatedReadingMinutes,
                archive.byteSize, archive.archivedAt, archive.lastAccessedAt
            ]
        )
        try dbConn.execute(
            sql: "UPDATE stories SET offlineStatus = ? WHERE id = ?",
            arguments: [status.rawValue, archive.storyID]
        )
    }

    nonisolated func fetchArchiveSync(storyID: Int) -> ArchivedArticle? {
        try? database.dbPool.read { dbConn in
            guard let row = try Row.fetchOne(dbConn, sql: "SELECT * FROM archives WHERE storyID = ?", arguments: [storyID]),
                  let urlString: String = row["sourceURL"],
                  let url = URL(string: urlString) else {
                return nil
            }
            return ArchivedArticle(
                storyID: row["storyID"],
                sourceURL: url,
                extractedTitle: row["extractedTitle"],
                byline: row["byline"],
                excerpt: row["excerpt"],
                readerHTMLPath: row["readerHTMLPath"],
                webArchivePath: row["webArchivePath"],
                pdfPath: row["pdfPath"],
                plainText: row["plainText"],
                estimatedReadingMinutes: row["estimatedReadingMinutes"],
                byteSize: row["byteSize"],
                archivedAt: row["archivedAt"],
                lastAccessedAt: row["lastAccessedAt"]
            )
        }
    }

    func fetchArchive(storyID: Int) async throws -> ArchivedArticle? {
        let fetched: ArchivedArticle? = try await database.dbPool.read { dbConn in
            guard let row = try Row.fetchOne(dbConn, sql: "SELECT * FROM archives WHERE storyID = ?", arguments: [storyID]),
                  let urlString: String = row["sourceURL"],
                  let url = URL(string: urlString) else {
                return nil
            }
            return ArchivedArticle(
                storyID: row["storyID"],
                sourceURL: url,
                extractedTitle: row["extractedTitle"],
                byline: row["byline"],
                excerpt: row["excerpt"],
                readerHTMLPath: row["readerHTMLPath"],
                webArchivePath: row["webArchivePath"],
                pdfPath: row["pdfPath"],
                plainText: row["plainText"],
                estimatedReadingMinutes: row["estimatedReadingMinutes"],
                byteSize: row["byteSize"],
                archivedAt: row["archivedAt"],
                lastAccessedAt: row["lastAccessedAt"]
            )
        }
        guard let fetched else { return nil }
        if Date.now.timeIntervalSince(fetched.lastAccessedAt) > 300 {
            try? await database.dbPool.write { dbConn in
                try dbConn.execute(sql: "UPDATE archives SET lastAccessedAt = ? WHERE storyID = ?", arguments: [Date.now, storyID])
            }
        }
        return fetched
    }

    // MARK: - Highlights

    func saveHighlight(_ highlight: ReadingHighlight) async throws {
        try await database.dbPool.write { dbConn in
            try dbConn.execute(
                sql: """
                INSERT OR REPLACE INTO highlights (id, storyID, quotedText, note, createdAt)
                VALUES (?, ?, ?, ?, ?)
                """,
                arguments: [highlight.id.uuidString, highlight.storyID, highlight.quotedText, highlight.note, highlight.createdAt]
            )
        }
    }

    func fetchHighlights(storyID: Int? = nil) async throws -> [ReadingHighlight] {
        try await database.dbPool.read { dbConn in
            let rows: [Row]
            if let storyID {
                rows = try Row.fetchAll(dbConn, sql: "SELECT * FROM highlights WHERE storyID = ? ORDER BY createdAt DESC", arguments: [storyID])
            } else {
                rows = try Row.fetchAll(dbConn, sql: "SELECT * FROM highlights ORDER BY createdAt DESC")
            }
            return rows.compactMap { row in
                guard let uuid = UUID(uuidString: row["id"]) else { return nil }
                return ReadingHighlight(
                    id: uuid,
                    storyID: row["storyID"],
                    quotedText: row["quotedText"],
                    note: row["note"],
                    createdAt: row["createdAt"]
                )
            }
        }
    }

    func deleteHighlight(id: UUID) async throws {
        try await database.dbPool.write { dbConn in
            try dbConn.execute(sql: "DELETE FROM highlights WHERE id = ?", arguments: [id.uuidString])
        }
    }

    // MARK: - Share Extension Queue

    func enqueueSharedURL(_ url: URL, title: String? = nil) async throws {
        try await database.dbPool.write { dbConn in
            try dbConn.execute(
                sql: "INSERT OR IGNORE INTO shared_queue (url, title, addedAt) VALUES (?, ?, ?)",
                arguments: [URLSanitizer.sanitize(url).absoluteString, title, Date.now]
            )
        }
    }

    func drainSharedQueue() async throws -> [SharedQueueItem] {
        try await database.dbPool.write { dbConn in
            let rows = try Row.fetchAll(dbConn, sql: "SELECT * FROM shared_queue ORDER BY addedAt ASC")
            try dbConn.execute(sql: "DELETE FROM shared_queue")
            return rows.compactMap { row in
                guard let urlStr: String = row["url"], let url = URL(string: urlStr) else { return nil }
                return SharedQueueItem(id: row["id"], url: url, title: row["title"], addedAt: row["addedAt"])
            }
        }
    }

    // MARK: - Backup Snapshot

    func buildBackupBundle(
        mutedDomains: [String],
        syncedSettingsJSON: Data? = nil,
        settingsUpdatedAt: Date? = nil
    ) async throws -> LocalBackupBundle {
        try await database.dbPool.read { dbConn in
            let bookmarked = try Int.fetchAll(dbConn, sql: "SELECT id FROM stories WHERE isBookmarked = 1")
            let read = try Int.fetchAll(dbConn, sql: "SELECT id FROM stories WHERE isRead = 1")
            let externalRows = try Row.fetchAll(
                dbConn,
                sql: """
                    SELECT id, url, title, isBookmarked, isSavedExternal
                    FROM stories
                    WHERE id >= 100000000 AND url IS NOT NULL AND (isBookmarked = 1 OR isSavedExternal = 1)
                    """
            )
            let externalLinks: [SyncedExternalLinkRecord] = externalRows.compactMap { row in
                guard let urlString: String = row["url"], let url = URL(string: urlString) else { return nil }
                return SyncedExternalLinkRecord(
                    storyID: row["id"],
                    url: url,
                    title: row["title"],
                    isBookmarked: row["isBookmarked"],
                    isSavedExternal: row["isSavedExternal"]
                )
            }
            let highlightRows = try Row.fetchAll(dbConn, sql: "SELECT * FROM highlights ORDER BY createdAt DESC")
            let highlights: [ReadingHighlight] = highlightRows.compactMap { row in
                guard let uuid = UUID(uuidString: row["id"]) else { return nil }
                return ReadingHighlight(
                    id: uuid,
                    storyID: row["storyID"],
                    quotedText: row["quotedText"],
                    note: row["note"],
                    createdAt: row["createdAt"]
                )
            }
            return LocalBackupBundle(
                bookmarkedStoryIDs: bookmarked,
                readStoryIDs: read,
                highlights: highlights,
                mutedDomains: mutedDomains,
                externalLinks: externalLinks.isEmpty ? nil : externalLinks,
                syncedSettingsJSON: syncedSettingsJSON,
                settingsUpdatedAt: settingsUpdatedAt
            )
        }
    }
}
