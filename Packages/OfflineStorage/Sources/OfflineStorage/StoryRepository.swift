import Foundation
import GRDB
import HNCore

public struct SharedQueueItem: Identifiable, Codable, Sendable {
    public let id: Int64
    public let url: URL
    public let title: String?
    public let addedAt: Date
}

/// Complete GRDB-backed repository for stories, comment trees, archives, highlights, and the Share Extension queue.
public actor StoryRepository {
    private let database: DatabaseManager

    public init(database: DatabaseManager) {
        self.database = database
    }

    // MARK: - Stories

    /// Upserts live HN stories while preserving local read state, bookmarks, and offline archive status.
    public func upsertStories(_ stories: [Story], for feed: FeedType) async throws {
        try await database.dbPool.write { db in
            for story in stories {
                let existing = try Row.fetchOne(
                    db,
                    sql: "SELECT feedTypesJSON, isRead, isBookmarked, offlineStatus FROM stories WHERE id = ?",
                    arguments: [story.id]
                )

                var feedSet: Set<FeedType> = [feed]
                var isRead = story.isRead
                var isBookmarked = story.isBookmarked
                var offlineStatus = story.offlineStatus.rawValue

                if let existing {
                    if let json: String = existing["feedTypesJSON"],
                       let decoded = try? JSONDecoder().decode(Set<FeedType>.self, from: Data(json.utf8)) {
                        feedSet.formUnion(decoded)
                    }
                    isRead = existing["isRead"]
                    isBookmarked = existing["isBookmarked"]
                    offlineStatus = existing["offlineStatus"]
                }

                let feedJSON = String(decoding: try JSONEncoder().encode(feedSet), as: UTF8.self)
                try db.execute(
                    sql: """
                    INSERT INTO stories (id, title, url, textHTML, author, score, commentCount, createdAt, feedTypesJSON, isRead, isBookmarked, offlineStatus)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        title = excluded.title,
                        url = excluded.url,
                        textHTML = excluded.textHTML,
                        score = excluded.score,
                        commentCount = excluded.commentCount,
                        feedTypesJSON = excluded.feedTypesJSON
                    """,
                    arguments: [
                        story.id, story.title, story.url?.absoluteString, story.textHTML,
                        story.author, story.score, story.commentCount, story.createdAt,
                        feedJSON, isRead, isBookmarked, offlineStatus
                    ]
                )
            }
        }
    }

    public func fetchStories(
        feed: FeedType? = nil,
        onlyOfflineReady: Bool = false,
        onlyBookmarked: Bool = false,
        mutedDomains: [String] = [],
        limit: Int = 100
    ) async throws -> [Story] {
        let fetchedStories = try await database.dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT * FROM stories ORDER BY createdAt DESC LIMIT ?",
                arguments: [limit * 2]
            )
            return rows.compactMap(Self.storyFromRow)
        }

        let mutedSet = Set(mutedDomains.map { $0.lowercased() })
        return fetchedStories
            .filter { story in
                if let feed, !story.feedTypes.contains(feed) { return false }
                if onlyOfflineReady && !story.offlineStatus.isAvailableOffline { return false }
                if onlyBookmarked && !story.isBookmarked { return false }
                if let domain = story.domain?.lowercased(), mutedSet.contains(domain) { return false }
                return true
            }
            .prefix(limit)
            .map { $0 }
    }

    public func searchOfflineStories(query: String, limit: Int = 50) async throws -> [Story] {
        let ids = try await database.searchOfflineStoryIDs(matching: query, limit: limit)
        guard !ids.isEmpty else { return [] }
        return try await database.dbPool.read { db in
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT * FROM stories WHERE id IN (\(placeholders))",
                arguments: StatementArguments(ids)
            )
            return rows.compactMap(Self.storyFromRow)
        }
    }

    public func markRead(storyID: Int, isRead: Bool = true) async throws {
        try await database.dbPool.write { db in
            try db.execute(sql: "UPDATE stories SET isRead = ? WHERE id = ?", arguments: [isRead, storyID])
        }
    }

    public func toggleBookmark(storyID: Int) async throws -> Bool {
        try await database.dbPool.write { db in
            let current = try Bool.fetchOne(db, sql: "SELECT isBookmarked FROM stories WHERE id = ?", arguments: [storyID]) ?? false
            let next = !current
            try db.execute(sql: "UPDATE stories SET isBookmarked = ? WHERE id = ?", arguments: [next, storyID])
            return next
        }
    }

    public func updateOfflineStatus(storyID: Int, status: OfflineStatus) async throws {
        try await database.dbPool.write { db in
            try db.execute(
                sql: "UPDATE stories SET offlineStatus = ? WHERE id = ?",
                arguments: [status.rawValue, storyID]
            )
        }
    }

    // MARK: - Comments & Collapsed State

    public func saveComments(_ comments: [Comment], for storyID: Int) async throws {
        try await database.dbPool.write { db in
            try db.execute(sql: "DELETE FROM comments WHERE storyID = ?", arguments: [storyID])
            for c in comments {
                try db.execute(
                    sql: """
                    INSERT INTO comments (id, storyID, parentID, author, textHTML, createdAt, depth, sortOrder, isDeleted)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [c.id, c.storyID, c.parentID, c.author, c.textHTML, c.createdAt, c.depth, c.sortOrder, c.isDeleted]
                )
            }
            try db.execute(
                sql: "UPDATE stories SET lastKnownCommentCount = ? WHERE id = ?",
                arguments: [comments.count, storyID]
            )
        }
    }

    public func fetchComments(for storyID: Int) async throws -> [Comment] {
        try await database.dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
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

    public func saveCollapsedCommentIDs(_ ids: Set<Int>, for storyID: Int) async throws {
        let json = String(decoding: try JSONEncoder().encode(Array(ids)), as: UTF8.self)
        try await database.dbPool.write { db in
            try db.execute(
                sql: "UPDATE stories SET collapsedCommentIDsJSON = ? WHERE id = ?",
                arguments: [json, storyID]
            )
        }
    }

    public func fetchCollapsedCommentIDs(for storyID: Int) async throws -> Set<Int> {
        try await database.dbPool.read { db in
            guard let json = try String.fetchOne(
                db,
                sql: "SELECT collapsedCommentIDsJSON FROM stories WHERE id = ?",
                arguments: [storyID]
            ), let decoded = try? JSONDecoder().decode([Int].self, from: Data(json.utf8)) else {
                return []
            }
            return Set(decoded)
        }
    }

    // MARK: - Archives

    public func saveArchive(_ archive: ArchivedArticle, status: OfflineStatus) async throws {
        try await database.dbPool.write { db in
            try db.execute(
                sql: """
                INSERT OR REPLACE INTO archives (
                    storyID, sourceURL, extractedTitle, byline, excerpt,
                    readerHTMLPath, webArchivePath, pdfPath, plainText,
                    estimatedReadingMinutes, byteSize, archivedAt, lastAccessedAt
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    archive.storyID, archive.sourceURL.absoluteString, archive.extractedTitle,
                    archive.byline, archive.excerpt, archive.readerHTMLPath, archive.webArchivePath,
                    archive.pdfPath, archive.plainText, archive.estimatedReadingMinutes,
                    archive.byteSize, archive.archivedAt, archive.lastAccessedAt
                ]
            )
            try db.execute(
                sql: "UPDATE stories SET offlineStatus = ? WHERE id = ?",
                arguments: [status.rawValue, archive.storyID]
            )
        }
    }

    public func fetchArchive(storyID: Int) async throws -> ArchivedArticle? {
        try await database.dbPool.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM archives WHERE storyID = ?", arguments: [storyID]) else {
                return nil
            }
            try db.execute(sql: "UPDATE archives SET lastAccessedAt = ? WHERE storyID = ?", arguments: [Date.now, storyID])
            guard let urlString: String = row["sourceURL"], let url = URL(string: urlString) else { return nil }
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
                lastAccessedAt: .now
            )
        }
    }

    // MARK: - Highlights

    public func saveHighlight(_ highlight: ReadingHighlight) async throws {
        try await database.dbPool.write { db in
            try db.execute(
                sql: """
                INSERT OR REPLACE INTO highlights (id, storyID, quotedText, note, createdAt)
                VALUES (?, ?, ?, ?, ?)
                """,
                arguments: [highlight.id.uuidString, highlight.storyID, highlight.quotedText, highlight.note, highlight.createdAt]
            )
        }
    }

    public func fetchHighlights(storyID: Int? = nil) async throws -> [ReadingHighlight] {
        try await database.dbPool.read { db in
            let rows: [Row]
            if let storyID {
                rows = try Row.fetchAll(db, sql: "SELECT * FROM highlights WHERE storyID = ? ORDER BY createdAt DESC", arguments: [storyID])
            } else {
                rows = try Row.fetchAll(db, sql: "SELECT * FROM highlights ORDER BY createdAt DESC")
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

    public func deleteHighlight(id: UUID) async throws {
        try await database.dbPool.write { db in
            try db.execute(sql: "DELETE FROM highlights WHERE id = ?", arguments: [id.uuidString])
        }
    }

    // MARK: - Share Extension Queue

    public func enqueueSharedURL(_ url: URL, title: String? = nil) async throws {
        try await database.dbPool.write { db in
            try db.execute(
                sql: "INSERT OR IGNORE INTO shared_queue (url, title, addedAt) VALUES (?, ?, ?)",
                arguments: [URLSanitizer.sanitize(url).absoluteString, title, Date.now]
            )
        }
    }

    public func drainSharedQueue() async throws -> [SharedQueueItem] {
        try await database.dbPool.write { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM shared_queue ORDER BY addedAt ASC")
            try db.execute(sql: "DELETE FROM shared_queue")
            return rows.compactMap { row in
                guard let urlStr: String = row["url"], let url = URL(string: urlStr) else { return nil }
                return SharedQueueItem(id: row["id"], url: url, title: row["title"], addedAt: row["addedAt"])
            }
        }
    }

    // MARK: - Backup Snapshot

    public func buildBackupBundle(mutedDomains: [String]) async throws -> LocalBackupBundle {
        let bookmarked = try await database.dbPool.read { db in
            try Int.fetchAll(db, sql: "SELECT id FROM stories WHERE isBookmarked = 1")
        }
        let read = try await database.dbPool.read { db in
            try Int.fetchAll(db, sql: "SELECT id FROM stories WHERE isRead = 1")
        }
        let highlights = try await fetchHighlights()
        return LocalBackupBundle(
            bookmarkedStoryIDs: bookmarked,
            readStoryIDs: read,
            highlights: highlights,
            mutedDomains: mutedDomains
        )
    }

    private static func storyFromRow(_ row: Row) -> Story? {
        let feedJSON: String = row["feedTypesJSON"] ?? "[]"
        let feeds = (try? JSONDecoder().decode(Set<FeedType>.self, from: Data(feedJSON.utf8))) ?? []
        let urlString: String? = row["url"]
        return Story(
            id: row["id"],
            title: row["title"],
            url: urlString.flatMap(URL.init(string:)),
            textHTML: row["textHTML"],
            author: row["author"],
            score: row["score"],
            commentCount: row["commentCount"],
            createdAt: row["createdAt"],
            feedTypes: feeds,
            isRead: row["isRead"],
            isBookmarked: row["isBookmarked"],
            offlineStatus: OfflineStatus(rawValue: row["offlineStatus"]) ?? .notDownloaded
        )
    }

    public func updateBookmarkFlag(storyID: Int, isBookmarked: Bool) async throws {
        try await database.dbPool.write { db in
            try db.execute(sql: "UPDATE stories SET isBookmarked = ? WHERE id = ?", arguments: [isBookmarked, storyID])
        }
    }
}
