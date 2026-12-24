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

@Test func evictionPrefersOffFeedAndReadStoriesCleansOrphansAndPrunesComments() async throws {
    let store = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let fileStore = store.fileStore
    let repo = store.repository

    let offFeedStory = Story(id: 301, title: "Yesterday Off-Feed", url: URL(string: "https://example.com/old"), author: "a", score: 10, commentCount: 1, createdAt: .now)
    let readTodayStory = Story(id: 302, title: "Read Today On-Feed", url: URL(string: "https://example.com/read"), author: "b", score: 20, commentCount: 1, createdAt: .now)
    let unreadTodayStory = Story(id: 303, title: "Unread Today On-Feed", url: URL(string: "https://example.com/unread"), author: "c", score: 30, commentCount: 1, createdAt: .now)

    // Initially all 3 in feed, then refresh feed so 301 falls off the front page
    try await repo.upsertStories([offFeedStory, readTodayStory, unreadTodayStory], for: .top)
    try await repo.upsertStories([readTodayStory, unreadTodayStory], for: .top)
    try await repo.markRead(storyID: 302, isRead: true)

    let chunk = Data(repeating: 0x42, count: 4_096)
    for story in [offFeedStory, readTodayStory, unreadTodayStory] {
        _ = try await fileStore.writeFile(chunk, storyID: story.id, filename: "reader.html")
        _ = try await fileStore.writeFile(chunk, storyID: story.id, filename: "reader_rendered.html")
        try await repo.saveArchive(
            ArchivedArticle(
                storyID: story.id, sourceURL: story.url!, extractedTitle: story.title,
                readerHTMLPath: "reader.html", plainText: "body", estimatedReadingMinutes: 1,
                byteSize: 4_096, archivedAt: .now, lastAccessedAt: .now
            ),
            status: .readerCached
        )
        try await repo.saveComments([
            Comment(id: story.id * 10, storyID: story.id, parentID: nil, author: "u", textHTML: "hi", createdAt: .now, depth: 0, sortOrder: 0)
        ], for: story.id)
    }
    // Create an orphaned partial folder (no `archives` row)
    _ = try await fileStore.writeFile(chunk, storyID: 999_999, filename: "partial.bin")

    // Budget fits only 1 story (~8,192 bytes per story on disk) -> orphan 999_999, off-feed 301, and read 302 evicted; unread 303 kept!
    try await fileStore.enforceStorageBudget(maxBytes: 10_000, database: store.database)

    #expect(try await repo.fetchArchive(storyID: 301) == nil)
    #expect(try await repo.fetchComments(for: 301).isEmpty)
    #expect(try await repo.fetchArchive(storyID: 302) == nil)
    #expect(try await repo.fetchComments(for: 302).isEmpty)
    #expect(try await repo.fetchArchive(storyID: 303) != nil)
    #expect(try await repo.fetchComments(for: 303).count == 1)
    #expect(await fileStore.totalDiskUsageBytes() <= 10_000)
}

@Test func protectedAndDownloadingFoldersSurviveBudgetEnforcement() async throws {
    let store = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let fileStore = store.fileStore
    let repo = store.repository

    let inFlightStory = Story(
        id: 401, title: "Active Download", url: URL(string: "https://example.com/active"),
        author: "a", score: 10, commentCount: 0, createdAt: .now, offlineStatus: .downloading
    )
    try await repo.upsertStories([inFlightStory], for: .top)
    try await repo.updateOfflineStatus(storyID: 401, status: .downloading)

    let payload = Data(repeating: 0x55, count: 4_096)
    await fileStore.beginProtecting(storyID: 402)
    let protectedURL = try await fileStore.writeFile(payload, storyID: 402, filename: "reader.html")
    let downloadingURL = try await fileStore.writeFile(payload, storyID: 401, filename: "page.webarchive")

    // Even with an aggressive 1 KB cap, neither the protected in-flight story nor the `.downloading` story is purged.
    try await fileStore.enforceStorageBudget(maxBytes: 1_024, database: store.database)

    #expect(FileManager.default.fileExists(atPath: protectedURL.path))
    #expect(FileManager.default.fileExists(atPath: downloadingURL.path))
    await fileStore.endProtecting(storyID: 402)
}

@Test func persistsReadingProgressPDFPageAndScopedSearch() async throws {
    let store = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let repo = store.repository

    let cachedBookmarked = Story(
        id: 501, title: "Rust Compiler Internals", url: URL(string: "https://example.com/rust"),
        author: "alice", score: 150, commentCount: 25, createdAt: .now
    )
    let uncachedStory = Story(
        id: 502, title: "Rust Async Runtime", url: URL(string: "https://example.com/rust2"),
        author: "bob", score: 80, commentCount: 10, createdAt: .now
    )
    try await repo.upsertStories([cachedBookmarked, uncachedStory], for: .top)
    _ = try await repo.toggleBookmark(storyID: 501)
    try await repo.saveArchive(
        ArchivedArticle(
            storyID: 501, sourceURL: cachedBookmarked.url!, extractedTitle: cachedBookmarked.title,
            plainText: "Borrow checker details.", estimatedReadingMinutes: 5, byteSize: 256
        ),
        status: .readerCached
    )

    try await repo.saveReadingProgress(0.64, for: 501)
    try await repo.savePDFPage(7, for: 501)
    #expect(abs(repo.fetchReadingProgressSync(for: 501) - 0.64) < 0.001)
    #expect(repo.fetchPDFPageSync(for: 501) == 7)

    let comments = [
        Comment(id: 5010, storyID: 501, parentID: nil, author: "u1", textHTML: "Great post", createdAt: .now, depth: 0, sortOrder: 0)
    ]
    try await repo.saveComments(comments, for: 501)
    let loaded = try await repo.fetchStory(id: 501)
    #expect(loaded?.lastKnownCommentCount == 1)

    let allRust = try await repo.searchOfflineStories(query: "Rust")
    #expect(Set(allRust.map(\.id)) == [501, 502])

    let offlineRust = try await repo.searchOfflineStories(query: "Rust", onlyOfflineReady: true)
    #expect(offlineRust.map(\.id) == [501])

    let bookmarkedRust = try await repo.searchOfflineStories(query: "Rust", onlyBookmarked: true)
    #expect(bookmarkedRust.map(\.id) == [501])
}

@Test func batchMultiSelectActionsAndMarkAllUnread() async throws {
    let store = try makeTempStore(); defer { try? FileManager.default.removeItem(at: store.directory) }
    let (repo, fileStore) = (store.repository, store.fileStore)

    let downloaded = Story(id: 601, title: "Downloaded Post", url: URL(string: "https://example.com/a"), author: "a", score: 10, commentCount: 0, createdAt: .now)
    let onlineOnly = Story(id: 602, title: "Online Only Post", url: URL(string: "https://example.com/b"), author: "b", score: 20, commentCount: 0, createdAt: .now)
    try await repo.upsertStories([downloaded, onlineOnly], for: .top)

    _ = try await fileStore.writeFile(Data("hello".utf8), storyID: 601, filename: "reader.html")
    try await repo.saveArchive(
        ArchivedArticle(
            storyID: 601, sourceURL: downloaded.url!, extractedTitle: downloaded.title,
            readerHTMLPath: "reader.html", plainText: "hello", estimatedReadingMinutes: 1, byteSize: 5
        ),
        status: .webArchiveOnly
    )

    try await repo.saveReadingProgress(0.75, for: 601)
    try await repo.savePDFPage(4, for: 601)
    try await repo.saveReadingProgress(0.50, for: 602)
    try await repo.markStoriesRead(ids: [601, 602], isRead: true)
    #expect(try await repo.fetchStory(id: 601)?.isRead == true)
    #expect(try await repo.fetchStory(id: 602)?.isRead == true)

    try await repo.markRead(storyID: 601, isRead: false)
    #expect(try await repo.fetchStory(id: 601)?.isRead == false)
    #expect(repo.fetchReadingProgressSync(for: 601) == 0.0)
    #expect(repo.fetchPDFPageSync(for: 601) == nil)

    try await repo.markRead(storyID: 601, isRead: true)
    let resetCount = try await repo.markAllUnread()
    #expect(resetCount == 2)
    #expect(try await repo.fetchStory(id: 601)?.isRead == false)
    #expect(try await repo.fetchStory(id: 602)?.isRead == false)
    #expect(repo.fetchReadingProgressSync(for: 602) == 0.0)

    _ = try await fileStore.writeFile(Data("{}".utf8), storyID: 602, filename: "raw_manifest.json")
    try await repo.updateOfflineStatus(storyID: 602, status: .downloading)
    try await repo.repairStaleDownloadingStatuses(fileStore: fileStore)
    #expect(try await repo.fetchStory(id: 602)?.offlineStatus == .stagedPendingProcessing)
    try await fileStore.removeArchive(for: 602)
    try await repo.updateOfflineStatus(storyID: 602, status: .notDownloaded)

    try await repo.setStoriesBookmarked(ids: [601, 602], isBookmarked: true)
    #expect(try await repo.fetchStories(onlyBookmarked: true).count == 2)
    try await repo.setStoriesBookmarked(ids: [602], isBookmarked: false)
    #expect(try await repo.fetchStories(onlyBookmarked: true).map(\.id) == [601])
}

@Test func savedExternalLinksDeleteLocalAndTombstoneMerge() async throws {
    let store = try makeTempStore(); defer { try? FileManager.default.removeItem(at: store.directory) }
    let (repo, fileStore) = (store.repository, store.fileStore)

    let downloaded = Story(id: 601, title: "Downloaded Post", url: URL(string: "https://example.com/a"), author: "a", score: 10, commentCount: 0, createdAt: .now)
    let onlineOnly = Story(id: 602, title: "Online Only Post", url: URL(string: "https://example.com/b"), author: "b", score: 20, commentCount: 0, createdAt: .now)
    try await repo.upsertStories([downloaded, onlineOnly], for: .top)
    _ = try await fileStore.writeFile(Data("hello".utf8), storyID: 601, filename: "reader.html")
    try await repo.saveArchive(
        ArchivedArticle(
            storyID: 601, sourceURL: downloaded.url!, extractedTitle: downloaded.title,
            readerHTMLPath: "reader.html", plainText: "hello", estimatedReadingMinutes: 1, byteSize: 5
        ),
        status: .webArchiveOnly
    )

    let extURL = URL(string: "https://example.org/linked-essay")!
    let syntheticID = URLSanitizer.stableSyntheticID(for: extURL)
    let extArchive = ArchivedArticle(
        storyID: syntheticID, sourceURL: extURL, extractedTitle: "Linked Essay",
        readerHTMLPath: "reader.html", plainText: "essay", estimatedReadingMinutes: 3, byteSize: 5
    )
    try await repo.saveEmbeddedLinkArchive(syntheticID: syntheticID, url: extURL, archive: extArchive, status: .readerCached)
    #expect(try await repo.fetchStories(feed: .top, onlyOfflineReady: true).map(\.id) == [601])

    try await repo.setSavedExternalFlag(storyID: syntheticID, isSaved: true)
    let offlineWithSaved = try await repo.fetchStories(feed: .top, onlyOfflineReady: true)
    #expect(Set(offlineWithSaved.map(\.id)) == [601, syntheticID])

    let deleted = try await repo.deleteLocalArchives(forStoryIDs: [601, 602], fileStore: fileStore)
    #expect(deleted == 1)
    #expect(try await repo.fetchStory(id: 601)?.offlineStatus == .notDownloaded)
    #expect(try await repo.fetchArchive(storyID: 601) == nil)
    #expect(try await repo.fetchStory(id: 602)?.offlineStatus == .notDownloaded)

    let settingsBlob = Data(#"{"hideReadStories":true}"#.utf8)
    let bundle = try await repo.buildBackupBundle(
        mutedDomains: ["spam.test"],
        syncedSettingsJSON: settingsBlob,
        settingsUpdatedAt: Date(timeIntervalSince1970: 1_750_000_000)
    )
    #expect(bundle.syncedSettingsJSON == settingsBlob)
    #expect(bundle.externalLinks?.contains(where: { $0.storyID == syntheticID && $0.title == "Linked Essay" }) == true)
}

@Test func syncTombstonesMergeAndPrune() {
    let now = Date.now
    let stale = Date(timeIntervalSinceNow: -45 * 86_400)
    var local = SyncTombstones(unbookmarkedIDs: [601: now, 999: stale], unmutedDomains: ["spam.test": now])
    let remote = SyncTombstones(unbookmarkedIDs: [602: now], deletedHighlightIDs: ["abc": now])
    var merged = local.merged(with: remote)
    merged.prune(olderThan: Date(timeIntervalSinceNow: -30 * 86_400))
    #expect(merged.unbookmarkedIDs[601] != nil)
    #expect(merged.unbookmarkedIDs[602] != nil)
    #expect(merged.unbookmarkedIDs[999] == nil)
    #expect(merged.deletedHighlightIDs["abc"] != nil)
    #expect(merged.unmutedDomains["spam.test"] != nil)
    local.prune(olderThan: Date(timeIntervalSinceNow: -30 * 86_400))
    #expect(local.unbookmarkedIDs[999] == nil)
}

@Test func archiveFileStoreWritesUnderPrivateSymlinkedContainerAndRejectsTraversal() async throws {
    // Physical iOS containers live under `/private/var/mobile/...` where `standardizedFileURL`
    // strips `/private` on existing directories but keeps `/private` on non-existent target files.
    let baseDir = URL(fileURLWithPath: "/private/tmp/ThreadbarePrivatePrefixTest-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: baseDir) }

    let fileStore = try ArchiveFileStore(baseDirectory: baseDir)
    let rawURL = try await fileStore.writeFile(Data("<html>hello</html>".utf8), storyID: 777, filename: "raw.html")
    #expect(FileManager.default.fileExists(atPath: rawURL.path))

    let nestedURL = try await fileStore.writeFile(Data("img".utf8), storyID: 777, filename: "media/img_0.png")
    #expect(FileManager.default.fileExists(atPath: nestedURL.path))
    #expect(await fileStore.totalDiskUsageBytes() > 0)

    await #expect(throws: (any Error).self) {
        _ = try await fileStore.writeFile(Data("nope".utf8), storyID: 777, filename: "../escape.txt")
    }
    await #expect(throws: (any Error).self) {
        _ = try await fileStore.writeFile(Data("nope".utf8), storyID: 777, filename: "/etc/passwd")
    }
}

@Test func updateOfflineStatusIfUnarchivedPreservesExistingArchiveAndRepairsDrift() async throws {
    let store = try makeTempStore(); defer { try? FileManager.default.removeItem(at: store.directory) }
    let (repo, fileStore) = (store.repository, store.fileStore)

    let archivedStory = Story(id: 801, title: "GitHub Repo", url: URL(string: "https://github.com/org/repo"), author: "dev", score: 42, commentCount: 3, createdAt: .now)
    let unarchivedStory = Story(id: 802, title: "Broken Link", url: URL(string: "https://example.invalid/404"), author: "dev", score: 5, commentCount: 0, createdAt: .now)
    try await repo.upsertStories([archivedStory, unarchivedStory], for: .top)

    try await repo.saveArchive(
        ArchivedArticle(
            storyID: 801,
            sourceURL: archivedStory.url!,
            extractedTitle: "org/repo",
            readerHTMLPath: "reader.html",
            plainText: "README body",
            estimatedReadingMinutes: 2,
            byteSize: 128
        ),
        status: .readerCached
    )

    // A stale/racing task reporting `.failed` or `.commentsOnlyPaywalled` must NOT overwrite the valid archive.
    let preservedAfterFail = try await repo.updateOfflineStatusIfUnarchived(storyID: 801, status: .failed)
    #expect(preservedAfterFail == .readerCached)
    #expect(try await repo.fetchStory(id: 801)?.offlineStatus == .readerCached)

    let preservedAfterPaywall = try await repo.updateOfflineStatusIfUnarchived(storyID: 801, status: .commentsOnlyPaywalled)
    #expect(preservedAfterPaywall == .readerCached)
    #expect(try await repo.fetchStory(id: 801)?.offlineStatus == .readerCached)

    // Unarchived stories still transition to `.failed` as expected.
    let unarchivedResult = try await repo.updateOfflineStatusIfUnarchived(storyID: 802, status: .failed)
    #expect(unarchivedResult == .failed)
    #expect(try await repo.fetchStory(id: 802)?.offlineStatus == .failed)

    // `repairStaleDownloadingStatuses` heals a drifted `.failed` status back to `.readerCached` when an archive row exists.
    try await repo.updateOfflineStatus(storyID: 801, status: .failed)
    try await repo.repairStaleDownloadingStatuses(fileStore: fileStore)
    #expect(try await repo.fetchStory(id: 801)?.offlineStatus == .readerCached)
}
