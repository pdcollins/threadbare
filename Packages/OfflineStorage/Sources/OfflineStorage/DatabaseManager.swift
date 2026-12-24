import Foundation
import GRDB
import HNCore

/// Manages the local SQLite database in WAL mode with FTS5 full-text search
/// across downloaded articles, story titles, and Hacker News comment threads.
public final class DatabaseManager: Sendable {
    public let dbPool: DatabasePool

    public init(databaseURL: URL, readOnly: Bool = false) throws {
        var config = Configuration()
        config.readonly = readOnly
        config.busyMode = .timeout(5.0)
        config.observesSuspensionNotifications = true
        config.prepareDatabase { database in
            if !readOnly {
                try database.execute(sql: "PRAGMA foreign_keys = ON")
            }
        }
        self.dbPool = try DatabasePool(path: databaseURL.path, configuration: config)
        if !readOnly {
            try migrator.migrate(dbPool)
        }
    }

    private var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_initial_schema") { database in
            try Self.createInitialTables(in: database)
        }
        migrator.registerMigration("v2_feed_ranks_and_story_search") { database in
            try database.create(table: "feed_entries", ifNotExists: true) { table in
                table.column("feed", .text).notNull()
                table.column("rank", .integer).notNull()
                table.column("storyID", .integer).notNull().indexed().references("stories", onDelete: .cascade)
                table.primaryKey(["feed", "storyID"])
            }
            try database.create(virtualTable: "story_fts", using: FTS5()) { table in
                table.synchronize(withTable: "stories")
                table.tokenizer = .unicode61()
                table.column("title")
                table.column("textHTML")
            }
        }
        migrator.registerMigration("v3_reading_progress") { database in
            try database.alter(table: "stories") { table in
                table.add(column: "readingProgress", .double).notNull().defaults(to: 0.0)
                table.add(column: "lastPDFPage", .integer)
            }
        }
        migrator.registerMigration("v4_saved_external_and_web_only_repair") { database in
            try database.alter(table: "stories") { table in
                table.add(column: "isSavedExternal", .boolean).notNull().defaults(to: false)
            }
            try database.execute(sql: """
                UPDATE stories
                SET offlineStatus = 'webArchiveOnly'
                WHERE offlineStatus = 'webArchiveCached'
                  AND id IN (
                      SELECT storyID FROM archives
                      WHERE readerHTMLPath IS NULL
                        AND pdfPath IS NULL
                        AND webArchivePath IS NOT NULL
                  )
                """)
        }
        migrator.registerMigration("v5_fts_rebuild_and_scoped_trigger") { database in
            try database.execute(sql: "DROP TRIGGER IF EXISTS \"__article_fts_au\"")
            try database.execute(sql: """
                CREATE TRIGGER "__article_fts_au" AFTER UPDATE OF extractedTitle, plainText ON archives BEGIN
                    INSERT INTO article_fts(article_fts, rowid, extractedTitle, plainText)
                    VALUES('delete', old.rowid, old.extractedTitle, old.plainText);
                    INSERT INTO article_fts(rowid, extractedTitle, plainText)
                    VALUES(new.rowid, new.extractedTitle, new.plainText);
                END
                """)
            try database.execute(sql: "INSERT INTO article_fts(article_fts) VALUES('rebuild')")
        }
        return migrator
    }

    private static func createInitialTables(in database: Database) throws {
        try database.create(table: "stories") { table in
            table.column("id", .integer).primaryKey()
            table.column("title", .text).notNull()
            table.column("url", .text)
            table.column("textHTML", .text)
            table.column("author", .text).notNull()
            table.column("score", .integer).notNull().defaults(to: 0)
            table.column("commentCount", .integer).notNull().defaults(to: 0)
            table.column("createdAt", .datetime).notNull()
            table.column("feedTypesJSON", .text).notNull().defaults(to: "[]")
            table.column("isRead", .boolean).notNull().defaults(to: false)
            table.column("isBookmarked", .boolean).notNull().defaults(to: false)
            table.column("offlineStatus", .text).notNull().defaults(to: OfflineStatus.notDownloaded.rawValue)
            table.column("lastKnownCommentCount", .integer).notNull().defaults(to: 0)
            table.column("collapsedCommentIDsJSON", .text).notNull().defaults(to: "[]")
        }

        try database.create(table: "comments") { table in
            table.column("id", .integer).primaryKey()
            table.column("storyID", .integer).notNull().indexed().references("stories", onDelete: .cascade)
            table.column("parentID", .integer)
            table.column("author", .text).notNull()
            table.column("textHTML", .text).notNull()
            table.column("createdAt", .datetime).notNull()
            table.column("depth", .integer).notNull()
            table.column("sortOrder", .integer).notNull()
            table.column("isDeleted", .boolean).notNull().defaults(to: false)
        }

        try database.create(table: "archives") { table in
            table.column("storyID", .integer).primaryKey().references("stories", onDelete: .cascade)
            table.column("sourceURL", .text).notNull()
            table.column("extractedTitle", .text).notNull()
            table.column("byline", .text)
            table.column("excerpt", .text)
            table.column("readerHTMLPath", .text)
            table.column("webArchivePath", .text)
            table.column("pdfPath", .text)
            table.column("plainText", .text).notNull()
            table.column("estimatedReadingMinutes", .integer).notNull().defaults(to: 1)
            table.column("byteSize", .integer).notNull().defaults(to: 0)
            table.column("archivedAt", .datetime).notNull()
            table.column("lastAccessedAt", .datetime).notNull()
        }

        try createSecondaryTables(in: database)
    }

    private static func createSecondaryTables(in database: Database) throws {
        try database.create(table: "highlights") { table in
            table.column("id", .text).primaryKey()
            table.column("storyID", .integer).notNull().indexed().references("stories", onDelete: .cascade)
            table.column("quotedText", .text).notNull()
            table.column("note", .text)
            table.column("createdAt", .datetime).notNull()
        }

        try database.create(table: "shared_queue") { table in
            table.autoIncrementedPrimaryKey("id")
            table.column("url", .text).notNull().unique()
            table.column("title", .text)
            table.column("addedAt", .datetime).notNull()
        }

        try database.create(virtualTable: "article_fts", using: FTS5()) { table in
            table.synchronize(withTable: "archives")
            table.tokenizer = .unicode61()
            table.column("extractedTitle")
            table.column("plainText")
        }

        try database.create(virtualTable: "comment_fts", using: FTS5()) { table in
            table.synchronize(withTable: "comments")
            table.tokenizer = .unicode61()
            table.column("author")
            table.column("textHTML")
        }
    }

    public func searchOfflineStoryIDs(
        matching query: String,
        onlyOfflineReady: Bool = false,
        onlyBookmarked: Bool = false,
        since: Date? = nil,
        limit: Int = 50
    ) async throws -> [Int] {
        guard let pattern = FTS5Pattern(matchingAllPrefixesIn: query) else { return [] }
        return try await dbPool.read { database in
            var filters: [String] = []
            var args: [DatabaseValueConvertible] = [pattern, pattern, pattern]
            if onlyOfflineReady {
                filters.append("s.offlineStatus IN ('stagedPendingProcessing', 'readerCached', 'webArchiveCached', 'webArchiveOnly', 'pdfCached', 'commentsOnlyPaywalled')")
            }
            if onlyBookmarked {
                filters.append("s.isBookmarked = 1")
            }
            if let since {
                filters.append("s.createdAt >= ?")
                args.append(since)
            }
            let whereClause = filters.isEmpty ? "" : "WHERE \(filters.joined(separator: " AND "))"
            args.append(max(1, limit))
            let sql = """
                WITH matched(storyID) AS (
                    SELECT storyID FROM archives
                    JOIN article_fts ON article_fts.rowid = archives.rowid
                    WHERE article_fts MATCH ?
                    UNION
                    SELECT DISTINCT storyID FROM comments
                    JOIN comment_fts ON comment_fts.rowid = comments.rowid
                    WHERE comment_fts MATCH ?
                    UNION
                    SELECT id AS storyID FROM stories
                    JOIN story_fts ON story_fts.rowid = stories.rowid
                    WHERE story_fts MATCH ?
                )
                SELECT s.id
                FROM matched m
                JOIN stories s ON s.id = m.storyID
                \(whereClause)
                ORDER BY s.createdAt DESC
                LIMIT ?
                """
            return try Int.fetchAll(database, sql: sql, arguments: StatementArguments(args))
        }
    }
}
