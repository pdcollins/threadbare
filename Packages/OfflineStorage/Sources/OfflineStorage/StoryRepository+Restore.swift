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
        highlights: [ReadingHighlight]
    ) async throws {
        let referencedIDs = Set(bookmarkedStoryIDs)
            .union(readStoryIDs)
            .union(highlights.map(\.storyID))

        try await database.dbPool.write { dbConn in
            for storyID in referencedIDs {
                try dbConn.execute(
                    sql: """
                    INSERT OR IGNORE INTO stories (id, title, author, createdAt)
                    VALUES (?, ?, ?, ?)
                    """,
                    arguments: [storyID, "Hacker News Story #\(storyID)", "[restored]", Date.now]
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
                try dbConn.execute(
                    sql: "UPDATE stories SET isBookmarked = 1 WHERE id = ?",
                    arguments: [storyID]
                )
            }

            for storyID in readStoryIDs {
                try dbConn.execute(
                    sql: "UPDATE stories SET isRead = 1 WHERE id = ?",
                    arguments: [storyID]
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
}
