import Foundation
@testable import OfflineStorage
import Testing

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
