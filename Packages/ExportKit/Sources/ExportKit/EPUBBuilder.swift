import Foundation
import HNCore
import ZIPFoundation

/// Builds a valid reflowable EPUB 3 file on-device from an archived story
/// (plus optional top HN comments as Chapter 2) ready to share directly into Apple Books.
public struct EPUBBuilder: Sendable {
    public init() {}

    public func buildEPUB(
        story: Story,
        articleHTML: String,
        comments: [Comment] = [],
        outputDirectory: URL
    ) throws -> URL {
        let safeTitle = story.title
            .replacingOccurrences(of: "[^a-zA-Z0-9 _-]", with: "", options: .regularExpression)
            .prefix(48)
        let epubURL = outputDirectory.appendingPathComponent("\(safeTitle).epub")
        try? FileManager.default.removeItem(at: epubURL)

        let archive = try Archive(url: epubURL, accessMode: .create)

        // 1. mimetype MUST be the first entry and uncompressed per EPUB 3 spec
        try addString("application/epub+zip", path: "mimetype", to: archive, compress: false)

        // 2. META-INF/container.xml
        let containerXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
        try addString(containerXML, path: "META-INF/container.xml", to: archive)

        // 3. Chapter 1: Article XHTML
        let escapedTitle = xmlEscape(story.title)
        let articleXHTML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <head><title>\(escapedTitle)</title></head>
          <body>
            <h1>\(escapedTitle)</h1>
            <p><em>Source: \(xmlEscape(story.domain ?? "Hacker News")) — \(story.score) points</em></p>
            \(articleHTML)
          </body>
        </html>
        """
        try addString(articleXHTML, path: "OEBPS/article.xhtml", to: archive)

        // 4. Optional Chapter 2: Top HN Comments
        let hasComments = !comments.isEmpty
        if hasComments {
            let items = comments.prefix(50).map { c in
                "<div style='margin-left:\(min(c.depth, 5) * 16)px;margin-bottom:12px;'><strong>\(xmlEscape(c.author))</strong><div>\(c.textHTML)</div></div>"
            }.joined(separator: "\n")
            let commentsXHTML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml">
              <head><title>Hacker News Discussion</title></head>
              <body><h1>Hacker News Discussion</h1>\(items)</body>
            </html>
            """
            try addString(commentsXHTML, path: "OEBPS/comments.xhtml", to: archive)
        }

        // 5. Navigation & Package OPF
        let navXHTML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
          <head><title>Table of Contents</title></head>
          <body>
            <nav epub:type="toc">
              <ol>
                <li><a href="article.xhtml">\(escapedTitle)</a></li>
                \(hasComments ? "<li><a href='comments.xhtml'>Hacker News Discussion</a></li>" : "")
              </ol>
            </nav>
          </body>
        </html>
        """
        try addString(navXHTML, path: "OEBPS/nav.xhtml", to: archive)

        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="uid">urn:hn:story:\(story.id)</dc:identifier>
            <dc:title>\(escapedTitle)</dc:title>
            <dc:creator>\(xmlEscape(story.author))</dc:creator>
            <dc:language>en</dc:language>
            <meta property="dcterms:modified">2026-12-22T00:00:00Z</meta>
          </metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="article" href="article.xhtml" media-type="application/xhtml+xml"/>
            \(hasComments ? "<item id='comments' href='comments.xhtml' media-type='application/xhtml+xml'/>" : "")
          </manifest>
          <spine>
            <itemref idref="article"/>
            \(hasComments ? "<itemref idref='comments'/>" : "")
          </spine>
        </package>
        """
        try addString(opf, path: "OEBPS/content.opf", to: archive)

        return epubURL
    }

    private func addString(_ content: String, path: String, to archive: Archive, compress: Bool = true) throws {
        let data = Data(content.utf8)
        try archive.addEntry(
            with: path,
            type: .file,
            uncompressedSize: Int64(data.count),
            compressionMethod: compress ? .deflate : .none
        ) { position, size in
            let start = Int(position)
            return data.subdata(in: start..<(start + size))
        }
    }

    private func xmlEscape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
