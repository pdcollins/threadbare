import Foundation
import HNCore
import OfflineStorage
import Testing

private struct CancelTestStore {
    let dir: URL
    let repo: StoryRepository
    let fileStore: ArchiveFileStore
}

private func makeCancelTestStore() throws -> CancelTestStore {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ThreadbareCancelTest-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let database = try DatabaseManager(databaseURL: dir.appendingPathComponent("test.sqlite"))
    return CancelTestStore(dir: dir, repo: StoryRepository(database: database), fileStore: try ArchiveFileStore(baseDirectory: dir))
}

@Test func cancelPhase1PreservesCompletedAndAlreadyStagedDownloads() async throws {
    let store = try makeCancelTestStore()
    defer { try? FileManager.default.removeItem(at: store.dir) }
    let (repo, fileStore) = (store.repo, store.fileStore)

    let completed = Story(id: 701, title: "Completed", url: URL(string: "https://example.com/done"), author: "a", score: 10, commentCount: 1, createdAt: .now)
    let partial = Story(id: 702, title: "Partial", url: URL(string: "https://example.com/part"), author: "b", score: 10, commentCount: 1, createdAt: .now)
    let staged = Story(id: 703, title: "Staged", url: URL(string: "https://example.com/staged"), author: "c", score: 10, commentCount: 0, createdAt: .now)
    let askHN = Story(id: 704, title: "Ask HN: Offline?", url: nil, textHTML: "<p>Discussion</p>", author: "d", score: 25, commentCount: 2, createdAt: .now)
    let paywalled = Story(id: 705, title: "Paywalled", url: URL(string: "https://example.com/paywall"), author: "e", score: 15, commentCount: 1, createdAt: .now)
    try await repo.upsertStories([completed, partial, staged, askHN, paywalled], for: .top)

    _ = try await fileStore.writeFile(Data("<p>Done</p>".utf8), storyID: 701, filename: "reader.html")
    let doneArchive = ArchivedArticle(storyID: 701, sourceURL: completed.url!, extractedTitle: "Completed", readerHTMLPath: "reader.html", plainText: "Done", estimatedReadingMinutes: 1, byteSize: 11)
    try await repo.saveArchive(doneArchive, status: .readerCached)
    _ = try await fileStore.writeFile(Data("partial".utf8), storyID: 702, filename: "raw.html")
    try await repo.updateOfflineStatus(storyID: 702, status: .downloading)
    try await repo.saveComments([Comment(id: 7_020, storyID: 702, parentID: 702, author: "u", textHTML: "<p>c</p>", createdAt: .now, depth: 0, sortOrder: 0)], for: 702)
    _ = try await fileStore.writeFile(Data("{}".utf8), storyID: 703, filename: "raw_manifest.json")
    try await repo.updateOfflineStatus(storyID: 703, status: .stagedPendingProcessing)
    try await repo.updateOfflineStatus(storyID: 704, status: .readerCached)
    try await repo.saveComments([Comment(id: 7_040, storyID: 704, parentID: 704, author: "u", textHTML: "<p>reply</p>", createdAt: .now, depth: 0, sortOrder: 0)], for: 704)
    try await repo.updateOfflineStatus(storyID: 705, status: .commentsOnlyPaywalled)

    let cleaned = try await repo.cleanupCancelledBatchDownloads(
        storyIDs: [701, 702, 703, 704, 705],
        fileStore: fileStore,
        preserveStaged: true
    )
    #expect(Set(cleaned) == [702])
    #expect(try await repo.fetchStory(id: 701)?.offlineStatus == .readerCached)
    #expect(try await repo.fetchStory(id: 702)?.offlineStatus == .notDownloaded)
    #expect(try await repo.fetchStory(id: 703)?.offlineStatus == .stagedPendingProcessing)
    #expect(try await repo.fetchStory(id: 704)?.offlineStatus == .readerCached)
    #expect(try await repo.fetchComments(for: 704).count == 1)
    #expect(try await repo.fetchStory(id: 705)?.offlineStatus == .commentsOnlyPaywalled)
    #expect(try await repo.fetchComments(for: 702).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fileStore.storyDirectoryURL(for: 702).path))
}

@Test func cancelPhase2CleansOnlyUnprocessedBatchItemsAndPreservesUnrelatedStaged() async throws {
    let store = try makeCancelTestStore()
    defer { try? FileManager.default.removeItem(at: store.dir) }
    let (repo, fileStore) = (store.repo, store.fileStore)

    let completed = Story(id: 711, title: "Completed", url: URL(string: "https://example.com/done"), author: "a", score: 10, commentCount: 0, createdAt: .now)
    let unprocessed = Story(id: 712, title: "Unprocessed", url: URL(string: "https://example.com/staged"), author: "b", score: 10, commentCount: 0, createdAt: .now)
    let unrelated = Story(id: 713, title: "Earlier BG Staged", url: URL(string: "https://example.com/earlier"), author: "c", score: 5, commentCount: 0, createdAt: .now)
    try await repo.upsertStories([completed, unprocessed, unrelated], for: .top)

    _ = try await fileStore.writeFile(Data("<p>Done</p>".utf8), storyID: 711, filename: "reader.html")
    let doneArchive = ArchivedArticle(storyID: 711, sourceURL: completed.url!, extractedTitle: "Completed", readerHTMLPath: "reader.html", plainText: "Done", estimatedReadingMinutes: 1, byteSize: 11)
    try await repo.saveArchive(doneArchive, status: .readerCached)
    _ = try await fileStore.writeFile(Data("{}".utf8), storyID: 712, filename: "raw_manifest.json")
    try await repo.updateOfflineStatus(storyID: 712, status: .stagedPendingProcessing)
    _ = try await fileStore.writeFile(Data("{}".utf8), storyID: 713, filename: "raw_manifest.json")
    try await repo.updateOfflineStatus(storyID: 713, status: .stagedPendingProcessing)

    let cleaned = try await repo.cleanupCancelledBatchDownloads(
        storyIDs: [711, 712],
        fileStore: fileStore,
        preserveStaged: false
    )
    #expect(Set(cleaned) == [712])
    #expect(try await repo.fetchStory(id: 711)?.offlineStatus == .readerCached)
    #expect(try await repo.fetchStory(id: 712)?.offlineStatus == .notDownloaded)
    #expect(try await repo.fetchStory(id: 713)?.offlineStatus == .stagedPendingProcessing)
    #expect(!FileManager.default.fileExists(atPath: fileStore.storyDirectoryURL(for: 712).path))
    #expect(FileManager.default.fileExists(atPath: fileStore.storyDirectoryURL(for: 713).appendingPathComponent("raw_manifest.json").path))
}
