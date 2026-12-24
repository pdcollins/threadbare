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
    let database: DatabaseManager

    public init(database: DatabaseManager) {
        self.database = database
    }

    // MARK: - Stories

    /// Upserts live HN stories while preserving local read state, bookmarks, offline archive status,
    /// and exact per-feed ranking order.
    public func upsertStories(_ stories: [Story], for feed: FeedType) async throws {
        try await writeFeedStories(stories, for: feed, startingRank: 0, replaceExistingRanks: true)
    }

    /// Appends a subsequent page of HN stories to `feed_entries` without replacing or reordering earlier ranks.
    public func appendFeedStories(_ stories: [Story], for feed: FeedType, startingRank: Int) async throws {
        try await writeFeedStories(stories, for: feed, startingRank: startingRank, replaceExistingRanks: false)
    }

    private func writeFeedStories(
        _ stories: [Story],
        for feed: FeedType,
        startingRank: Int,
        replaceExistingRanks: Bool
    ) async throws {
        try await database.dbPool.write { dbConn in
            if replaceExistingRanks {
                try dbConn.execute(sql: "DELETE FROM feed_entries WHERE feed = ?", arguments: [feed.rawValue])
            }

            for (offset, story) in stories.enumerated() {
                let rank = startingRank + offset
                let merged = try Self.mergedLocalState(for: story, feed: feed, in: dbConn)
                try dbConn.execute(
                    sql: """
                    INSERT INTO stories (id, title, url, textHTML, author, score, commentCount, createdAt, feedTypesJSON, isRead, isBookmarked, offlineStatus)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        title = excluded.title, url = excluded.url, textHTML = excluded.textHTML,
                        author = excluded.author, score = excluded.score, commentCount = excluded.commentCount,
                        createdAt = excluded.createdAt, feedTypesJSON = excluded.feedTypesJSON
                    """,
                    arguments: [
                        story.id, story.title, story.url?.absoluteString, story.textHTML,
                        story.author, story.score, story.commentCount, story.createdAt,
                        merged.feedJSON, merged.isRead, merged.isBookmarked, merged.offlineStatus
                    ]
                )
                try dbConn.execute(
                    sql: "INSERT OR REPLACE INTO feed_entries (feed, rank, storyID) VALUES (?, ?, ?)",
                    arguments: [feed.rawValue, rank, story.id]
                )
            }
        }
    }

    private struct MergedLocalStoryState {
        let feedJSON: String
        let isRead: Bool
        let isBookmarked: Bool
        let offlineStatus: String
    }

    private static func mergedLocalState(
        for story: Story,
        feed: FeedType,
        in dbConn: Database
    ) throws -> MergedLocalStoryState {
        var feedSet: Set<FeedType> = [feed]
        var isRead = story.isRead
        var isBookmarked = story.isBookmarked
        var offlineStatus = story.offlineStatus.rawValue
        if let existing = try Row.fetchOne(
            dbConn,
            sql: "SELECT feedTypesJSON, isRead, isBookmarked, offlineStatus FROM stories WHERE id = ?",
            arguments: [story.id]
        ) {
            if let json: String = existing["feedTypesJSON"],
               let decoded = try? JSONDecoder().decode(Set<FeedType>.self, from: Data(json.utf8)) {
                feedSet.formUnion(decoded)
            }
            isRead = existing["isRead"]
            isBookmarked = existing["isBookmarked"]
            offlineStatus = existing["offlineStatus"]
        }
        let feedData = try JSONEncoder().encode(feedSet)
        return MergedLocalStoryState(
            feedJSON: String(bytes: feedData, encoding: .utf8) ?? "[]",
            isRead: isRead,
            isBookmarked: isBookmarked,
            offlineStatus: offlineStatus
        )
    }

    /// Ensures a story row exists in `stories` without modifying `feed_entries` rankings,
    /// so Algolia search results and deep-linked stories satisfy archive/comment foreign keys.
    public func ensureStoryExists(_ story: Story) async throws {
        let feedData = try JSONEncoder().encode(story.feedTypes)
        let feedJSON = String(bytes: feedData, encoding: .utf8) ?? "[]"
        try await database.dbPool.write { dbConn in
            try dbConn.execute(
                sql: """
                INSERT OR IGNORE INTO stories (
                    id, title, url, textHTML, author, score, commentCount, createdAt,
                    feedTypesJSON, isRead, isBookmarked, offlineStatus
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    story.id, story.title, story.url?.absoluteString, story.textHTML,
                    story.author, story.score, story.commentCount, story.createdAt,
                    feedJSON, story.isRead, story.isBookmarked, story.offlineStatus.rawValue
                ]
            )
        }
    }
}

public extension StoryRepository {
    func fetchStories(byIDs ids: [Int]) async throws -> [Int: Story] {
        guard !ids.isEmpty else { return [:] }
        return try await database.dbPool.read { dbConn in
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            let rows = try Row.fetchAll(
                dbConn,
                sql: "SELECT * FROM stories WHERE id IN (\(placeholders))",
                arguments: StatementArguments(ids)
            )
            return Dictionary(uniqueKeysWithValues: rows.compactMap(Self.storyFromRow).map { ($0.id, $0) })
        }
    }

    func fetchStory(id: Int) async throws -> Story? {
        try await database.dbPool.read { dbConn in
            guard let row = try Row.fetchOne(dbConn, sql: "SELECT * FROM stories WHERE id = ?", arguments: [id]) else {
                return nil
            }
            return Self.storyFromRow(row)
        }
    }

    func fetchStories(
        feed: FeedType? = nil,
        onlyOfflineReady: Bool = false,
        onlyBookmarked: Bool = false,
        hideRead: Bool = false,
        mutedDomains: [String] = [],
        limit: Int = 100
    ) async throws -> [Story] {
        let fetchLimit = mutedDomains.isEmpty ? limit : limit * 3
        let filter = StoryQueryFilter(
            feed: feed, onlyOfflineReady: onlyOfflineReady, onlyBookmarked: onlyBookmarked, hideRead: hideRead, limit: fetchLimit
        )
        let fetchedStories = try await database.dbPool.read { dbConn -> [Story] in
            let query = try Self.makeFetchQuery(in: dbConn, filter: filter)
            let rows = try Row.fetchAll(dbConn, sql: query.sql, arguments: StatementArguments(query.args))
            return rows.compactMap(Self.storyFromRow)
        }

        guard !mutedDomains.isEmpty else { return fetchedStories }
        let mutedSet = Set(mutedDomains.map { $0.lowercased() })
        return Array(
            fetchedStories
                .filter { story in
                    guard let domain = story.domain?.lowercased() else { return true }
                    return !mutedSet.contains(domain)
                }
                .prefix(limit)
        )
    }

    private struct StoryQueryFilter {
        let feed: FeedType?
        let onlyOfflineReady: Bool
        let onlyBookmarked: Bool
        let hideRead: Bool
        let limit: Int
    }

    private static func makeFetchQuery(
        in dbConn: Database,
        filter: StoryQueryFilter
    ) throws -> (sql: String, args: [DatabaseValueConvertible]) {
        var clauses: [String] = []
        var args: [DatabaseValueConvertible] = []

        if filter.onlyBookmarked { clauses.append("s.isBookmarked = 1") }
        if filter.onlyOfflineReady {
            clauses.append("s.offlineStatus IN ('stagedPendingProcessing', 'readerCached', 'webArchiveCached', 'webArchiveOnly', 'pdfCached', 'commentsOnlyPaywalled')")
        }
        if filter.hideRead { clauses.append("s.isRead = 0") }

        let sql: String
        if let feed = filter.feed {
            let hasFeedEntries = (try Int.fetchOne(
                dbConn, sql: "SELECT COUNT(*) FROM feed_entries WHERE feed = ?", arguments: [feed.rawValue]
            ) ?? 0) > 0

            if hasFeedEntries {
                if filter.onlyOfflineReady {
                    let feedClause = "(EXISTS (SELECT 1 FROM feed_entries fe WHERE fe.storyID = s.id AND fe.feed = ?) OR s.isSavedExternal = 1)"
                    clauses.append(feedClause)
                    args.append(feed.rawValue)
                    let whereClause = clauses.isEmpty ? "" : "WHERE \(clauses.joined(separator: " AND "))"
                    sql = """
                        SELECT s.* FROM stories s
                        LEFT JOIN feed_entries fe ON fe.storyID = s.id AND fe.feed = ?
                        \(whereClause)
                        ORDER BY CASE WHEN fe.rank IS NULL THEN 1 ELSE 0 END ASC, fe.rank ASC, s.createdAt DESC
                        LIMIT ?
                        """
                    args.insert(feed.rawValue, at: 0)
                } else {
                    clauses.append("fe.feed = ?")
                    args.append(feed.rawValue)
                    let whereClause = clauses.isEmpty ? "" : "WHERE \(clauses.joined(separator: " AND "))"
                    sql = "SELECT s.* FROM stories s JOIN feed_entries fe ON fe.storyID = s.id \(whereClause) ORDER BY fe.rank ASC LIMIT ?"
                }
            } else {
                if filter.onlyOfflineReady {
                    clauses.append("(s.feedTypesJSON LIKE ? OR s.isSavedExternal = 1)")
                } else {
                    clauses.append("s.feedTypesJSON LIKE ?")
                }
                args.append("%\"\(feed.rawValue)\"%")
                let whereClause = clauses.isEmpty ? "" : "WHERE \(clauses.joined(separator: " AND "))"
                sql = "SELECT s.* FROM stories s \(whereClause) ORDER BY s.createdAt DESC LIMIT ?"
            }
        } else {
            let whereClause = clauses.isEmpty ? "" : "WHERE \(clauses.joined(separator: " AND "))"
            sql = "SELECT s.* FROM stories s \(whereClause) ORDER BY s.createdAt DESC LIMIT ?"
        }

        args.append(filter.limit)
        return (sql, args)
    }

    func searchOfflineStories(
        query: String,
        since: Date? = nil,
        onlyOfflineReady: Bool = false,
        onlyBookmarked: Bool = false,
        limit: Int = 50
    ) async throws -> [Story] {
        let ids = try await database.searchOfflineStoryIDs(matching: query, limit: limit * 2)
        guard !ids.isEmpty else { return [] }
        return try await database.dbPool.read { dbConn in
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            var clauses = ["id IN (\(placeholders))"]
            if onlyOfflineReady {
                clauses.append("offlineStatus IN ('stagedPendingProcessing', 'readerCached', 'webArchiveCached', 'webArchiveOnly', 'pdfCached', 'commentsOnlyPaywalled')")
            }
            if onlyBookmarked {
                clauses.append("isBookmarked = 1")
            }
            let rows = try Row.fetchAll(
                dbConn,
                sql: "SELECT * FROM stories WHERE \(clauses.joined(separator: " AND "))",
                arguments: StatementArguments(ids)
            )
            let byID = Dictionary(uniqueKeysWithValues: rows.compactMap(Self.storyFromRow).map { ($0.id, $0) })
            let matched = ids.compactMap { byID[$0] }
            let filtered = since.map { cutoff in matched.filter { $0.createdAt >= cutoff } } ?? matched
            return Array(filtered.prefix(limit))
        }
    }

    func markRead(storyID: Int, isRead: Bool = true) async throws {
        try await database.dbPool.write { dbConn in
            if isRead {
                try dbConn.execute(sql: "UPDATE stories SET isRead = 1 WHERE id = ?", arguments: [storyID])
            } else {
                try dbConn.execute(
                    sql: "UPDATE stories SET isRead = 0, readingProgress = 0.0, lastPDFPage = NULL WHERE id = ?",
                    arguments: [storyID]
                )
            }
        }
    }

    @discardableResult
    func markAllUnread() async throws -> Int {
        try await database.dbPool.write { dbConn in
            let count = try Int.fetchOne(dbConn, sql: "SELECT COUNT(*) FROM stories WHERE isRead = 1") ?? 0
            try dbConn.execute(sql: "UPDATE stories SET isRead = 0, readingProgress = 0.0, lastPDFPage = NULL WHERE isRead = 1 OR readingProgress > 0 OR lastPDFPage IS NOT NULL")
            return count
        }
    }

    func markStoriesRead(ids: [Int], isRead: Bool) async throws {
        guard !ids.isEmpty else { return }
        try await database.dbPool.write { dbConn in
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            if isRead {
                try dbConn.execute(
                    sql: "UPDATE stories SET isRead = 1 WHERE id IN (\(placeholders))",
                    arguments: StatementArguments(ids)
                )
            } else {
                try dbConn.execute(
                    sql: "UPDATE stories SET isRead = 0, readingProgress = 0.0, lastPDFPage = NULL WHERE id IN (\(placeholders))",
                    arguments: StatementArguments(ids)
                )
            }
        }
    }

    func setStoriesBookmarked(ids: [Int], isBookmarked: Bool) async throws {
        guard !ids.isEmpty else { return }
        try await database.dbPool.write { dbConn in
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            var args: [DatabaseValueConvertible] = [isBookmarked]
            args.append(contentsOf: ids)
            try dbConn.execute(
                sql: "UPDATE stories SET isBookmarked = ? WHERE id IN (\(placeholders))",
                arguments: StatementArguments(args)
            )
        }
    }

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

    func setSavedExternalFlag(storyID: Int, isSaved: Bool) async throws {
        try await database.dbPool.write { dbConn in
            try dbConn.execute(sql: "UPDATE stories SET isSavedExternal = ? WHERE id = ?", arguments: [isSaved, storyID])
        }
    }

    func fetchSavedExternalFlag(storyID: Int) async throws -> Bool {
        try await database.dbPool.read { dbConn in
            try Bool.fetchOne(dbConn, sql: "SELECT isSavedExternal FROM stories WHERE id = ?", arguments: [storyID]) ?? false
        }
    }

    func toggleBookmark(storyID: Int) async throws -> Bool {
        try await database.dbPool.write { dbConn in
            let current = try Bool.fetchOne(dbConn, sql: "SELECT isBookmarked FROM stories WHERE id = ?", arguments: [storyID]) ?? false
            let next = !current
            try dbConn.execute(sql: "UPDATE stories SET isBookmarked = ? WHERE id = ?", arguments: [next, storyID])
            return next
        }
    }

    func updateOfflineStatus(storyID: Int, status: OfflineStatus) async throws {
        try await database.dbPool.write { dbConn in
            try dbConn.execute(
                sql: "UPDATE stories SET offlineStatus = ? WHERE id = ?",
                arguments: [status.rawValue, storyID]
            )
        }
    }

    /// Clears any stale `.downloading` rows left behind after a crash or cancelled sync,
    /// promoting any row that already has a staged `raw_manifest.json` on disk to `.stagedPendingProcessing`
    /// so completed Phase 1 downloads are never lost.
    func repairStaleDownloadingStatuses(fileStore: ArchiveFileStore) async throws {
        let stagedIDs = Set(await fileStore.listStagedStoryIDs())
        try await database.dbPool.write { dbConn in
            let staleIDs = try Int.fetchAll(
                dbConn,
                sql: "SELECT id FROM stories WHERE offlineStatus = 'downloading'"
            )
            for id in staleIDs {
                let nextStatus: OfflineStatus = stagedIDs.contains(id) ? .stagedPendingProcessing : .notDownloaded
                try dbConn.execute(
                    sql: "UPDATE stories SET offlineStatus = ? WHERE id = ?",
                    arguments: [nextStatus.rawValue, id]
                )
            }
            for id in stagedIDs {
                try dbConn.execute(
                    sql: """
                        UPDATE stories
                        SET offlineStatus = 'stagedPendingProcessing'
                        WHERE id = ? AND offlineStatus IN ('notDownloaded', 'failed')
                        """,
                    arguments: [id]
                )
            }
        }
    }

    /// Clears any stale `.downloading` rows left behind after a crash or cancelled sync.
    func resetStaleDownloadingStatuses() async throws {
        try await database.dbPool.write { dbConn in
            try dbConn.execute(
                sql: "UPDATE stories SET offlineStatus = 'notDownloaded' WHERE offlineStatus = 'downloading'"
            )
        }
    }

    func updateBookmarkFlag(storyID: Int, isBookmarked: Bool) async throws {
        try await database.dbPool.write { dbConn in
            try dbConn.execute(sql: "UPDATE stories SET isBookmarked = ? WHERE id = ?", arguments: [isBookmarked, storyID])
        }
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

    static func storyFromRow(_ row: Row) -> Story? {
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
            offlineStatus: OfflineStatus(rawValue: row["offlineStatus"]) ?? .notDownloaded,
            lastKnownCommentCount: row["lastKnownCommentCount"] ?? 0
        )
    }
}
