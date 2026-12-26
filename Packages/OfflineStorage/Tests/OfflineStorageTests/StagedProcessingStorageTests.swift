import Foundation
import HNCore
@testable import OfflineStorage
import Testing

@Test func moveFileRenamesInPlaceReplacesDestinationAndRejectsTraversal() async throws {
    let tempBase = FileManager.default.temporaryDirectory
        .appendingPathComponent("ThreadbareMoveFileTest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempBase) }

    let store = try ArchiveFileStore(baseDirectory: tempBase)
    let payload = Data("<html><body>Fallback content</body></html>".utf8)
    _ = try await store.writeFile(payload, storyID: 42, filename: "raw.html")

    let movedURL = try await store.moveFile(storyID: 42, from: "raw.html", to: "web_fallback.html")
    #expect(movedURL.lastPathComponent == "web_fallback.html")
    #expect(try Data(contentsOf: movedURL) == payload)

    let dir = try await store.storyDirectory(for: 42)
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("raw.html").path))

    var threwTraversal = false
    do {
        _ = try await store.moveFile(storyID: 42, from: "web_fallback.html", to: "../escape.html")
    } catch {
        threwTraversal = true
    }
    #expect(threwTraversal)
}

@Test func stagedProcessingOrderPrioritizesBookmarksPrimaryRankThenEmbeddedLinks() async throws {
    let tempBase = FileManager.default.temporaryDirectory
        .appendingPathComponent("ThreadbareOrderTest-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempBase) }

    let database = try DatabaseManager(databaseURL: tempBase.appendingPathComponent("test.sqlite"))
    let repo = StoryRepository(database: database)

    let now = Date.now
    let storyRank0 = Story(id: 100, title: "Top #1", url: URL(string: "https://a.example/1"), author: "a", score: 100, commentCount: 10, createdAt: now)
    let storyRank1 = Story(id: 101, title: "Top #2", url: URL(string: "https://a.example/2"), author: "a", score: 90, commentCount: 8, createdAt: now)
    let storyRank2Bookmarked = Story(id: 102, title: "Bookmarked #3", url: URL(string: "https://a.example/3"), author: "a", score: 80, commentCount: 5, createdAt: now, isBookmarked: true)
    try await repo.upsertStories([storyRank0, storyRank1, storyRank2Bookmarked], for: .top)
    try await repo.updateBookmarkFlag(storyID: 102, isBookmarked: true)

    let embeddedID = 150_000_001
    let embeddedArchive = ArchivedArticle(
        storyID: embeddedID,
        sourceURL: URL(string: "https://linked.example/doc")!,
        extractedTitle: "Embedded Link",
        readerHTMLPath: "reader.html",
        plainText: "Embedded body text",
        estimatedReadingMinutes: 1,
        byteSize: 128
    )
    try await repo.saveEmbeddedLinkArchive(
        syntheticID: embeddedID,
        url: URL(string: "https://linked.example/doc")!,
        archive: embeddedArchive,
        status: .stagedPendingProcessing
    )

    let unknownSyntheticID = 150_000_999
    let unordered = [unknownSyntheticID, embeddedID, 101, 100, 102]
    let ordered = await repo.fetchStagedProcessingOrder(for: unordered)

    #expect(ordered == [102, 100, 101, embeddedID, unknownSyntheticID])
}

@Test func upgradeArchiveWebArchiveUpdatesPathByteSizeAndStatusAtomically() async throws {
    let tempBase = FileManager.default.temporaryDirectory
        .appendingPathComponent("ThreadbareUpgradeTest-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempBase) }

    let database = try DatabaseManager(databaseURL: tempBase.appendingPathComponent("test.sqlite"))
    let repo = StoryRepository(database: database)

    let story = Story(id: 500, title: "Article", url: URL(string: "https://example.com/a"), author: "bob", score: 50, commentCount: 2, createdAt: .now)
    try await repo.ensureStoryExists(story)

    let initial = ArchivedArticle(
        storyID: 500,
        sourceURL: URL(string: "https://example.com/a")!,
        extractedTitle: "Article",
        readerHTMLPath: "reader.html",
        webArchivePath: "web_fallback.html",
        plainText: "Clean article text",
        estimatedReadingMinutes: 1,
        byteSize: 2_000
    )
    try await repo.saveArchive(initial, status: .readerCached)

    try await repo.upgradeArchiveWebArchive(
        storyID: 500,
        webArchivePath: "page.webarchive",
        byteSizeDelta: 3_500,
        status: .webArchiveCached
    )

    let upgradedArchive = try #require(try await repo.fetchArchive(storyID: 500))
    let upgradedStory = try #require(try await repo.fetchStory(id: 500))
    #expect(upgradedArchive.webArchivePath == "page.webarchive")
    #expect(upgradedArchive.byteSize == 5_500)
    #expect(upgradedStory.offlineStatus == .webArchiveCached)
}

@Test func offlineFilterPreservesDownloadedStoriesAfterFeedRotation() async throws {
    let tempBase = FileManager.default.temporaryDirectory
        .appendingPathComponent("ThreadbareOfflineRotationTest-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempBase) }

    let database = try DatabaseManager(databaseURL: tempBase.appendingPathComponent("test.sqlite"))
    let repo = StoryRepository(database: database)

    let rotatedOut = Story(id: 610, title: "Earlier Top Story", url: URL(string: "https://example.com/old"), author: "a", score: 100, commentCount: 5, createdAt: .now)
    let newerTop = Story(id: 611, title: "Newer Top Story", url: URL(string: "https://example.com/new"), author: "b", score: 90, commentCount: 4, createdAt: .now)
    try await repo.upsertStories([rotatedOut], for: .top)
    try await repo.updateOfflineStatus(storyID: 610, status: .readerCached)
    try await repo.upsertStories([newerTop], for: .top)

    let offlineAfterRotation = try await repo.fetchStories(feed: .top, onlyOfflineReady: true)
    #expect(offlineAfterRotation.map(\.id) == [610])
    #expect(await repo.fetchOfflineReadyStoryCount() == 1)
}
