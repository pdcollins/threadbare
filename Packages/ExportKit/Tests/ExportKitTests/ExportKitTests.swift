@testable import ExportKit
import Foundation
import HNCore
import Testing
import ZIPFoundation

@Test func buildsValidEPUBArchiveWithXHTMLCommentsAndImages() throws {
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
        .appendingPathComponent("ExportKitTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    // Create a sample local image referenced by the HTML
    let imgData = Data([0x89, 0x50, 0x4E, 0x47])
    try imgData.write(to: tmp.appendingPathComponent("img_0.png"))

    // Intentionally include loose HTML5 (<br>, <img>, &nbsp;) to verify XHTML normalization
    let looseHTML = "<p>Hello&nbsp;offline<br>world.<img src=\"img_0.png\" alt=\"chart\"></p>"
    let comments = [
        Comment(
            id: 1,
            storyID: 12345,
            parentID: nil,
            author: "dang",
            textHTML: "Great article.<p>Second paragraph &amp; more.",
            createdAt: .now,
            depth: 0,
            sortOrder: 0
        )
    ]

    let epubURL = try EPUBBuilder().buildEPUB(
        story: story,
        articleHTML: looseHTML,
        comments: comments,
        mediaDirectory: tmp,
        outputDirectory: tmp
    )
    #expect(FileManager.default.fileExists(atPath: epubURL.path))

    let archive = try Archive(url: epubURL, accessMode: .read)
    let entryPaths = archive.map(\.path)
    #expect(entryPaths.first == "mimetype")
    #expect(entryPaths.contains("META-INF/container.xml"))
    #expect(entryPaths.contains("OEBPS/article.xhtml"))
    #expect(entryPaths.contains("OEBPS/comments.xhtml"))
    #expect(entryPaths.contains("OEBPS/content.opf"))
    #expect(entryPaths.contains("OEBPS/img_0.png"))

    // Validate OEBPS/article.xhtml parses as strict XML
    var articleData = Data()
    if let entry = archive["OEBPS/article.xhtml"] {
        _ = try archive.extract(entry) { chunk in articleData.append(chunk) }
    }
    let parser = XMLParser(data: articleData)
    #expect(parser.parse())
}

@Test func fallsBackToStoryIDFilenameForNonASCIITitle() throws {
    let story = Story(id: 777, title: "日本語のタイトル", author: "user", score: 10, commentCount: 0, createdAt: .now)
    let tmp = FileManager.default.temporaryDirectory
    let epubURL = try EPUBBuilder().buildEPUB(story: story, articleHTML: "<p>Hi</p>", outputDirectory: tmp)
    defer { try? FileManager.default.removeItem(at: epubURL) }
    #expect(epubURL.lastPathComponent == "HN-777.epub")
}

@Test func exportsMarkdownWithHighlights() {
    let story = Story(id: 1, title: "SQLite FTS5 Guide", author: "alice", score: 99, commentCount: 12, createdAt: .now)
    let highlight = ReadingHighlight(storyID: 1, quotedText: "FTS5 makes offline search instant.", note: "Use unicode61")
    let markdown = MarkdownExporter().exportNotes(story: story, highlights: [highlight])
    #expect(markdown.contains("# SQLite FTS5 Guide"))
    #expect(markdown.contains("> FTS5 makes offline search instant."))
    #expect(markdown.contains("Use unicode61"))
}
