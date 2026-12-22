import Foundation
import GRDB
import HNCore

/// Manages the local SQLite database in WAL mode with FTS5 full-text search
/// across both downloaded articles and Hacker News comment threads.
public final class DatabaseManager: Sendable {
    public let dbPool: DatabasePool

    public init(databaseURL: URL) throws {
        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        self.dbPool = try DatabasePool(path: databaseURL.path, configuration: config)
        try migrator.migrate(dbPool)
    }

    private var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_initial_schema") { db in
            try db.create(table: "stories") { t in
                t.column("id", .integer).primaryKey()
                t.column("title", .text).notNull()
                t.column("url", .text)
                t.column("textHTML", .text)
                t.column("author", .text).notNull()
                t.column("score", .integer).notNull().defaults(to: 0)
                t.column("commentCount", .integer).notNull().defaults(to: 0)
                t.column("createdAt", .datetime).notNull()
                t.column("feedTypesJSON", .text).notNull().defaults(to: "[]")
                t.column("isRead", .boolean).notNull().defaults(to: false)
                t.column("isBookmarked", .boolean).notNull().defaults(to: false)
                t.column("offlineStatus", .text).notNull().defaults(to: OfflineStatus.notDownloaded.rawValue)
                t.column("lastKnownCommentCount", .integer).notNull().defaults(to: 0)
                t.column("collapsedCommentIDsJSON", .text).notNull().defaults(to: "[]")
            }

            try db.create(table: "comments") { t in
                t.column("id", .integer).primaryKey()
                t.column("storyID", .integer).notNull().indexed().references("stories", onDelete: .cascade)
                t.column("parentID", .integer)
                t.column("author", .text).notNull()
                t.column("textHTML", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("depth", .integer).notNull()
                t.column("sortOrder", .integer).notNull()
                t.column("isDeleted", .boolean).notNull().defaults(to: false)
            }

            try db.create(table: "archives") { t in
                t.column("storyID", .integer).primaryKey().references("stories", onDelete: .cascade)
                t.column("sourceURL", .text).notNull()
                t.column("extractedTitle", .text).notNull()
                t.column("byline", .text)
                t.column("excerpt", .text)
                t.column("readerHTMLPath", .text)
                t.column("webArchivePath", .text)
                t.column("pdfPath", .text)
                t.column("plainText", .text).notNull()
                t.column("estimatedReadingMinutes", .integer).notNull().defaults(to: 1)
                t.column("byteSize", .integer).notNull().defaults(to: 0)
                t.column("archivedAt", .datetime).notNull()
                t.column("lastAccessedAt", .datetime).notNull()
            }

            try db.create(table: "highlights") { t in
                t.column("id", .text).primaryKey()
                t.column("storyID", .integer).notNull().indexed().references("stories", onDelete: .cascade)
                t.column("quotedText", .text).notNull()
                t.column("note", .text)
                t.column("createdAt", .datetime).notNull()
            }

            try db.create(table: "shared_queue") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("url", .text).notNull().unique()
                t.column("title", .text)
                t.column("addedAt", .datetime).notNull()
            }

            // FTS5 Full-Text Search across offline article bodies and titles
            try db.create(virtualTable: "article_fts", using: FTS5()) { t in
                t.synchronize(withTable: "archives")
                t.tokenizer = .unicode61()
                t.column("extractedTitle")
                t.column("plainText")
            }

            // FTS5 Full-Text Search across offline comments
            try db.create(virtualTable: "comment_fts", using: FTS5()) { t in
                t.synchronize(withTable: "comments")
                t.tokenizer = .unicode61()
                t.column("author")
                t.column("textHTML")
            }
        }
        return migrator
    }

    public func searchOfflineStoryIDs(matching query: String, limit: Int = 50) async throws -> [Int] {
        guard let pattern = FTS5Pattern(matchingAllPrefixesIn: query) else { return [] }
        return try await dbPool.read { db in
            let sql = """
                SELECT storyID FROM archives
                JOIN article_fts ON article_fts.rowid = archives.rowid
                WHERE article_fts MATCH ?
                UNION
                SELECT DISTINCT storyID FROM comments
                JOIN comment_fts ON comment_fts.rowid = comments.rowid
                WHERE comment_fts MATCH ?
                LIMIT ?
                """
            return try Int.fetchAll(db, sql: sql, arguments: [pattern, pattern, limit])
        }
    }
}
