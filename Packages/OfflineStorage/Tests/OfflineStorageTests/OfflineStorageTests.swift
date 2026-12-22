import Foundation
import HNCore
@testable import OfflineStorage
import Testing

private struct TempStore {
    let directory: URL
    let database: DatabaseManager
    let fileStore: ArchiveFileStore
    let repository: StoryRepository
}

private func makeTempStore() throws -> TempStore {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("OfflineStorageTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let database = try DatabaseManager(databaseURL: dir.appendingPathComponent("test.sqlite"))
    let fileStore = try ArchiveFileStore(baseDirectory: dir)
    let repository = StoryRepository(database: database)
    return TempStore(directory: dir, database: database, fileStore: fileStore, repository: repository)
}

@Test func preservesFeedRankingAndLocalFlagsOnUpsert() async throws {
    let store = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let repo = store.repository

    let olderTopStory = Story(id: 10, title: "Ranked #1 Older", author: "alice", score: 500, commentCount: 100, createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    let newerSecondStory = Story(id: 20, title: "Ranked #2 Newer", author: "bob", score: 120, commentCount: 20, createdAt: Date(timeIntervalSince1970: 1_700_050_000))

    try await repo.upsertStories([olderTopStory, newerSecondStory], for: .top)
    _ = try await repo.toggleBookmark(storyID: 10)
    try await repo.markRead(storyID: 20, isRead: true)

    // Re-upsert fresh network data and verify local flags + exact HN rank order survive
    try await repo.upsertStories([olderTopStory, newerSecondStory], for: .top)
    let fetched = try await repo.fetchStories(feed: .top)
    #expect(fetched.map(\.id) == [10, 20])
    #expect(fetched[0].isBookmarked == true)
    #expect(fetched[1].isRead == true)
}

@Test func searchesArticlesCommentsAndTitlesViaFTS5() async throws {
    let store = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let repo = store.repository

    let storyA = Story(id: 1, title: "Understanding SQLite WAL Mode", url: URL(string: "https://example.com/wal"), author: "pg", score: 200, commentCount: 10, createdAt: .now)
    let storyB = Story(id: 2, title: "Unrelated Title", url: URL(string: "https://example.com/other"), author: "dang", score: 100, commentCount: 5, createdAt: .now)
    try await repo.upsertStories([storyA, storyB], for: .top)

    let archive = ArchivedArticle(
        storyID: 2,
        sourceURL: URL(string: "https://example.com/other")!,
        extractedTitle: "Deep Dive into WebAssembly",
        plainText: "WebAssembly runs sandboxed bytecode natively.",
        estimatedReadingMinutes: 4,
        byteSize: 512
    )
    try await repo.saveArchive(archive, status: .readerCached)

    let comment = Comment(
        id: 999,
        storyID: 1,
        parentID: nil,
        author: "commenter",
        textHTML: "Checkpoints flush frames back to the main database file.",
        createdAt: .now,
        depth: 0,
        sortOrder: 0
    )
    try await repo.saveComments([comment], for: 1)

    let titleHits = try await repo.searchOfflineStories(query: "SQLite")
    #expect(titleHits.map(\.id) == [1])

    let bodyHits = try await repo.searchOfflineStories(query: "bytecode")
    #expect(bodyHits.map(\.id) == [2])

    let commentHits = try await repo.searchOfflineStories(query: "Checkpoints")
    #expect(commentHits.map(\.id) == [1])
}

@Test func restoresHighlightsOnFreshDatabaseWithoutForeignKeyFailure() async throws {
    let store = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let repo = store.repository

    let highlight = ReadingHighlight(storyID: 4242, quotedText: "Offline first is fast.", note: "Great point")
    try await repo.applyRestoredMetadata(
        bookmarkedStoryIDs: [4242],
        readStoryIDs: [4242, 9999],
        highlights: [highlight]
    )

    let restoredHighlights = try await repo.fetchHighlights(storyID: 4242)
    #expect(restoredHighlights.count == 1)
    #expect(restoredHighlights.first?.quotedText == "Offline first is fast.")

    let bookmarked = try await repo.fetchStories(onlyBookmarked: true)
    #expect(bookmarked.map(\.id) == [4242])
}

@Test func enforcesLRUStorageBudgetAndPreservesBookmarkedArchives() async throws {
    let store = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let database = store.database
    let fileStore = store.fileStore
    let repo = store.repository

    let bookmarked = Story(id: 100, title: "Keep Me", url: URL(string: "https://example.com/1"), author: "a", score: 10, commentCount: 0, createdAt: .now)
    let evictable = Story(id: 200, title: "Evict Me", url: URL(string: "https://example.com/2"), author: "b", score: 10, commentCount: 0, createdAt: .now)
    try await repo.upsertStories([bookmarked, evictable], for: .top)
    _ = try await repo.toggleBookmark(storyID: 100)

    let payload = Data(repeating: 0x41, count: 4096)
    _ = try await fileStore.writeFile(payload, storyID: 100, filename: "reader.html")
    _ = try await fileStore.writeFile(payload, storyID: 200, filename: "reader.html")

    let oldDate = Date(timeIntervalSinceNow: -3600)
    try await repo.saveArchive(
        ArchivedArticle(storyID: 100, sourceURL: bookmarked.url!, extractedTitle: "Keep Me", readerHTMLPath: "reader.html", plainText: "x", estimatedReadingMinutes: 1, byteSize: 4096, archivedAt: oldDate, lastAccessedAt: oldDate),
        status: .readerCached
    )
    try await repo.saveArchive(
        ArchivedArticle(storyID: 200, sourceURL: evictable.url!, extractedTitle: "Evict Me", readerHTMLPath: "reader.html", plainText: "y", estimatedReadingMinutes: 1, byteSize: 4096, archivedAt: oldDate, lastAccessedAt: oldDate),
        status: .readerCached
    )

    try await fileStore.enforceStorageBudget(maxBytes: 5000, database: database)

    #expect(try await repo.fetchArchive(storyID: 100) != nil)
    #expect(try await repo.fetchArchive(storyID: 200) == nil)

    try await fileStore.clearAllArchives(database: database, preserveBookmarked: false)
    #expect(await fileStore.totalDiskUsageBytes() == 0)
    #expect(try await repo.fetchArchive(storyID: 100) == nil)
}
