import Foundation
import HNCore
import Testing
@testable import ExportKit

@Test func buildsValidEPUBArchive() throws {
    let story = Story(
        id: 12345,
        title: "Offline Reading on iPhone Duo",
        url: URL(string: "https://example.com/duo"),
        author: "pg",
        score: 250,
        commentCount: 42,
        createdAt: .now
    )
    let tmp = FileManager.default.temporaryDirectory
    let epubURL = try EPUBBuilder().buildEPUB(
        story: story,
        articleHTML: "<p>Hello offline world.</p>",
        outputDirectory: tmp
    )
    #expect(FileManager.default.fileExists(atPath: epubURL.path))
    try? FileManager.default.removeItem(at: epubURL)
}

@Test func exportsMarkdownWithHighlights() {
    let story = Story(id: 1, title: "SQLite FTS5 Guide", author: "alice", score: 99, commentCount: 12, createdAt: .now)
    let hl = ReadingHighlight(storyID: 1, quotedText: "FTS5 makes offline search instant.", note: "Use unicode61")
    let md = MarkdownExporter().exportNotes(story: story, highlights: [hl])
    #expect(md.contains("# SQLite FTS5 Guide"))
    #expect(md.contains("> FTS5 makes offline search instant."))
    #expect(md.contains("Use unicode61"))
}
