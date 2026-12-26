#if DEBUG
import Foundation
import GRDB
import HNCore
import OfflineStorage

/// Synchronously resets or seeds local SQLite + OfflineArchive fixtures during DEBUG QA launches
/// so the first UI frame renders deterministically with zero network races.
enum QAFixtureSeeder {
    private static let defaultsKeysToClear = [
        "downloadSettings",
        "readerTypography",
        "iCloudSyncEnabled",
        "commentsPaneSide",
        "threadbare.lastCloudSyncDate",
        "threadbare.syncedSettingsUpdatedAt",
        "threadbare.readStateResetAt"
    ]

    static func resetState(database: DatabaseManager, fileStore: ArchiveFileStore) {
        for key in defaultsKeysToClear {
            UserDefaults.standard.removeObject(forKey: key)
        }
        try? database.dbPool.write { dbConn in
            try dbConn.execute(sql: "DELETE FROM highlights")
            try dbConn.execute(sql: "DELETE FROM comments")
            try dbConn.execute(sql: "DELETE FROM archives")
            try dbConn.execute(sql: "DELETE FROM feed_entries")
            try dbConn.execute(sql: "DELETE FROM shared_queue")
            try dbConn.execute(sql: "DELETE FROM stories")
        }
        let archiveRoot = fileStore.storyDirectoryURL(for: 0).deletingLastPathComponent()
        if let children = try? FileManager.default.contentsOfDirectory(at: archiveRoot, includingPropertiesForKeys: nil) {
            for item in children {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }

    @discardableResult
    static func seedFixtures(
        database: DatabaseManager,
        fileStore: ArchiveFileStore,
        seedShareQueue: Bool
    ) -> [FeedType: [Story]] {
        let now = Date.now
        let stories = QAFixtureContent.makeStories(referenceDate: now)
        let commentsByStory = QAFixtureContent.makeComments(referenceDate: now)
        let archives = writeArchiveFilesOnDisk(fileStore: fileStore, referenceDate: now)

        try? database.dbPool.write { dbConn in
            try insertStoriesAndFeeds(stories, in: dbConn)
            try insertArchives(archives, in: dbConn)
            try insertEmbeddedLinkStub(fileStore: fileStore, referenceDate: now, in: dbConn)
            try insertComments(commentsByStory, in: dbConn)
            try insertHighlights(referenceDate: now, in: dbConn)
            if seedShareQueue {
                try dbConn.execute(
                    sql: "INSERT OR IGNORE INTO shared_queue (url, title, addedAt) VALUES (?, ?, ?)",
                    arguments: ["https://news.ycombinator.com/item?id=900101", "Queued HN Story", now]
                )
            }
        }

        var grouped: [FeedType: [Story]] = [:]
        for feed in FeedType.allCases {
            grouped[feed] = stories.filter { $0.feedTypes.contains(feed) }
        }
        return grouped
    }

    private static func insertStoriesAndFeeds(_ stories: [Story], in dbConn: Database) throws {
        var rankByFeed: [FeedType: Int] = [:]
        for story in stories {
            let feedData = try JSONEncoder().encode(story.feedTypes)
            let feedJSON = String(bytes: feedData, encoding: .utf8) ?? "[]"
            try dbConn.execute(
                sql: """
                INSERT OR REPLACE INTO stories (
                    id, title, url, textHTML, author, score, commentCount, createdAt,
                    feedTypesJSON, isRead, isBookmarked, offlineStatus, lastKnownCommentCount
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    story.id, story.title, story.url?.absoluteString, story.textHTML,
                    story.author, story.score, story.commentCount, story.createdAt,
                    feedJSON, story.isRead, story.isBookmarked, story.offlineStatus.rawValue,
                    story.lastKnownCommentCount
                ]
            )
            for feed in story.feedTypes {
                let rank = rankByFeed[feed, default: 0]
                rankByFeed[feed] = rank + 1
                try dbConn.execute(
                    sql: "INSERT OR REPLACE INTO feed_entries (feed, rank, storyID) VALUES (?, ?, ?)",
                    arguments: [feed.rawValue, rank, story.id]
                )
            }
        }
    }

    private static func insertArchives(_ entries: [(ArchivedArticle, OfflineStatus)], in dbConn: Database) throws {
        for (archive, status) in entries {
            try dbConn.execute(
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
            try dbConn.execute(
                sql: "UPDATE stories SET offlineStatus = ? WHERE id = ?",
                arguments: [status.rawValue, archive.storyID]
            )
        }
    }

    private static func insertComments(_ commentsByStory: [Int: [Comment]], in dbConn: Database) throws {
        for comments in commentsByStory.values {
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
        }
    }

    private static func insertHighlights(referenceDate: Date, in dbConn: Database) throws {
        let highlights: [ReadingHighlight] = [
            ReadingHighlight(
                id: UUID(uuidString: "11111111-1111-1111-1111-111111111101")!,
                storyID: QAFixtureIDs.flagshipReader,
                quotedText: "Reliable offline reading starts with separating raw network capture from presentation formatting.",
                note: "Key two-phase sync invariant",
                createdAt: referenceDate.addingTimeInterval(-1_200)
            ),
            ReadingHighlight(
                id: UUID(uuidString: "11111111-1111-1111-1111-111111111102")!,
                storyID: QAFixtureIDs.flagshipReader,
                quotedText: "Typography updates inject CSS directly into the warm WebView pool",
                note: nil,
                createdAt: referenceDate.addingTimeInterval(-600)
            )
        ]
        for item in highlights {
            try dbConn.execute(
                sql: "INSERT OR REPLACE INTO highlights (id, storyID, quotedText, note, createdAt) VALUES (?, ?, ?, ?, ?)",
                arguments: [item.id.uuidString, item.storyID, item.quotedText, item.note, item.createdAt]
            )
        }
    }
}
#endif
