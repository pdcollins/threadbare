import Foundation
import GRDB
import HNCore

public extension StoryRepository {
    /// Applies restored bookmarks, read flags, and highlights from a local JSON backup
    /// or CloudKit Private Database merge without disturbing local offline archives.
    func applyRestoredMetadata(
        bookmarkedStoryIDs: [Int],
        readStoryIDs: [Int],
        highlights: [ReadingHighlight]
    ) async throws {
        for highlight in highlights {
            try await saveHighlight(highlight)
        }
        for storyID in bookmarkedStoryIDs {
            try await setBookmark(storyID: storyID, isBookmarked: true)
        }
        for storyID in readStoryIDs {
            try await markRead(storyID: storyID, isRead: true)
        }
    }

    func setBookmark(storyID: Int, isBookmarked: Bool) async throws {
        try await updateBookmarkFlag(storyID: storyID, isBookmarked: isBookmarked)
    }
}
