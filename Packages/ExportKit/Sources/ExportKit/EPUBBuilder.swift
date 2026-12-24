import Foundation
import HNCore
import SwiftSoup
import ZIPFoundation

private struct BundledMediaItem {
    let id: String
    let filename: String
    let mediaType: String
    let data: Data
}

/// Builds a valid reflowable EPUB 3 file on-device from an archived story
/// (including local offline images and optional top HN comments as Chapter 2)
/// ready to share directly into Apple Books.
public struct EPUBBuilder: Sendable {
    public init() {}

    public func buildEPUB(
        story: Story,
        articleHTML: String,
        comments: [HNCore.Comment] = [],
        mediaDirectory: URL? = nil,
        outputDirectory: URL
    ) throws -> URL {
        let epubURL = outputDirectory.appendingPathComponent("\(safeFilename(for: story)).epub")
        try? FileManager.default.removeItem(at: epubURL)

        let archive = try Archive(url: epubURL, accessMode: .create)

        // 1. mimetype MUST be the first entry and uncompressed per EPUB 3 spec
        try addString("application/epub+zip", path: "mimetype", to: archive, compress: false)
        try addString(containerXML(), path: "META-INF/container.xml", to: archive)

        let mediaItems = collectLocalImages(referencedIn: articleHTML, mediaDirectory: mediaDirectory)
        for item in mediaItems {
            try addData(item.data, path: "OEBPS/\(item.filename)", to: archive)
        }

        let articleXHTML = makeArticleXHTML(story: story, articleHTML: articleHTML)
        try addString(articleXHTML, path: "OEBPS/article.xhtml", to: archive)

        let hasComments = !comments.isEmpty
        if hasComments {
            try addString(makeCommentsXHTML(comments: comments), path: "OEBPS/comments.xhtml", to: archive)
        }

        try addString(makeNavXHTML(title: resolvedTitle(for: story), hasComments: hasComments), path: "OEBPS/nav.xhtml", to: archive)
        try addString(
            makePackageOPF(story: story, hasComments: hasComments, mediaItems: mediaItems),
            path: "OEBPS/content.opf",
            to: archive
        )

        return epubURL
    }

    private func resolvedTitle(for story: Story) -> String {
        let trimmed = story.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Hacker News Post #\(story.id)" : trimmed
    }

    private func safeFilename(for story: Story) -> String {
        let cleaned = story.title
            .replacingOccurrences(of: "[^a-zA-Z0-9 _-]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(48)
        return cleaned.isEmpty ? "HN-\(story.id)" : String(cleaned)
    }

    private func containerXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
    }

    private func makeArticleXHTML(story: Story, articleHTML: String) -> String {
        let escapedTitle = xmlEscape(resolvedTitle(for: story))
        let normalizedBody = normalizeToXHTML(articleHTML)
        let subtitle = story.isExternalLinkPost
            ? "Source: \(xmlEscape(story.domain ?? "Saved Link"))"
            : "Source: \(xmlEscape(story.domain ?? "Hacker News")) — \(story.score) points"
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <head><title>\(escapedTitle)</title></head>
          <body>
            <h1>\(escapedTitle)</h1>
            <p><em>\(subtitle)</em></p>
            \(normalizedBody)
          </body>
        </html>
        """
    }

    private func makeCommentsXHTML(comments: [HNCore.Comment]) -> String {
        let items = comments.prefix(50).map { comment in
            let indent = min(comment.depth, 5) * 16
            let bodyXHTML = normalizeToXHTML(comment.textHTML)
            return "<div style=\"margin-left:\(indent)px;margin-bottom:12px;\"><strong>\(xmlEscape(comment.author))</strong><div>\(bodyXHTML)</div></div>"
        }.joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <head><title>Hacker News Discussion</title></head>
          <body><h1>Hacker News Discussion</h1>\(items)</body>
        </html>
        """
    }

    private func makeNavXHTML(title: String, hasComments: Bool) -> String {
        let escapedTitle = xmlEscape(title)
        let commentsItem = hasComments ? "<li><a href=\"comments.xhtml\">Hacker News Discussion</a></li>" : ""
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
          <head><title>Table of Contents</title></head>
          <body>
            <nav epub:type="toc">
              <ol>
                <li><a href="article.xhtml">\(escapedTitle)</a></li>
                \(commentsItem)
              </ol>
            </nav>
          </body>
        </html>
        """
    }

    private func makePackageOPF(story: Story, hasComments: Bool, mediaItems: [BundledMediaItem]) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let modifiedTimestamp = formatter.string(from: .now)

        let escapedTitle = xmlEscape(resolvedTitle(for: story))
        let commentsManifest = hasComments
            ? "<item id=\"comments\" href=\"comments.xhtml\" media-type=\"application/xhtml+xml\"/>"
            : ""
        let commentsSpine = hasComments ? "<itemref idref=\"comments\"/>" : ""
        let mediaManifest = mediaItems.map { item in
            let encodedHref = item.filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item.filename
            return "<item id=\"\(item.id)\" href=\"\(xmlEscape(encodedHref))\" media-type=\"\(item.mediaType)\"/>"
        }.joined(separator: "\n            ")

        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="uid">urn:hn:story:\(story.id)</dc:identifier>
            <dc:title>\(escapedTitle)</dc:title>
            <dc:creator>\(xmlEscape(story.author))</dc:creator>
            <dc:language>en</dc:language>
            <meta property="dcterms:modified">\(modifiedTimestamp)</meta>
          </metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="article" href="article.xhtml" media-type="application/xhtml+xml"/>
            \(commentsManifest)
            \(mediaManifest)
          </manifest>
          <spine>
            <itemref idref="article"/>
            \(commentsSpine)
          </spine>
        </package>
        """
    }

    private static let reservedEPUBEntries: Set<String> = [
        "article.xhtml", "comments.xhtml", "nav.xhtml", "content.opf", "mimetype"
    ]

    private func collectLocalImages(referencedIn html: String, mediaDirectory: URL?) -> [BundledMediaItem] {
        guard let mediaDirectory,
              let doc = try? SwiftSoup.parseBodyFragment(html),
              let images = try? doc.select("img[src]") else {
            return []
        }

        let resolvedRoot = mediaDirectory.resolvingSymlinksInPath().standardized
        let rootPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        var items: [BundledMediaItem] = []
        var seen = Set<String>()
        for (index, img) in images.array().enumerated() {
            guard let rawSrc = try? img.attr("src") else { continue }
            let trimmed = rawSrc.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.contains("://"),
                  !trimmed.lowercased().hasPrefix("data:"),
                  !trimmed.hasPrefix("/"),
                  !trimmed.hasPrefix("./"),
                  !trimmed.contains("..") else { continue }
            let decodedPath = trimmed.removingPercentEncoding ?? trimmed
            guard !Self.reservedEPUBEntries.contains(decodedPath.lowercased()),
                  seen.insert(decodedPath).inserted else { continue }
            let fileURL = resolvedRoot.appendingPathComponent(decodedPath).standardized
            guard fileURL.path.hasPrefix(rootPrefix),
                  FileManager.default.fileExists(atPath: fileURL.path),
                  fileURL.resolvingSymlinksInPath().standardized.path.hasPrefix(rootPrefix),
                  let data = try? Data(contentsOf: fileURL) else { continue }
            items.append(BundledMediaItem(
                id: "img-\(index)",
                filename: decodedPath,
                mediaType: mimeType(for: fileURL.pathExtension),
                data: data
            ))
        }
        return items
    }

    private func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "png": "image/png"
        case "webp": "image/webp"
        case "gif": "image/gif"
        case "svg": "image/svg+xml"
        case "avif": "image/avif"
        default: "image/jpeg"
        }
    }

    /// Converts loose HTML5 fragments into well-formed XHTML so Apple Books parses chapters cleanly.
    private func normalizeToXHTML(_ html: String) -> String {
        let cleaned = stripIllegalXMLControlChars(html)
        guard let doc = try? SwiftSoup.parseBodyFragment(cleaned) else {
            return "<p>\(xmlEscape(cleaned))</p>"
        }
        _ = try? doc.select("script, style, noscript, iframe, object, embed").remove()
        if let body = doc.body() {
            removeHTMLComments(in: body)
        }
        doc.outputSettings()
            .syntax(syntax: .xml)
            .escapeMode(.xhtml)
            .charset(.utf8)
        let rawXHTML = (try? doc.body()?.html()) ?? "<p>\(xmlEscape(cleaned))</p>"
        return stripIllegalXMLControlChars(rawXHTML)
    }

    private func removeHTMLComments(in node: Node) {
        for child in node.getChildNodes() {
            if child is SwiftSoup.Comment {
                try? child.remove()
            } else {
                removeHTMLComments(in: child)
            }
        }
    }

    private func stripIllegalXMLControlChars(_ text: String) -> String {
        String(text.unicodeScalars.filter { scalar in
            let value = scalar.value
            return value == 0x09 || value == 0x0A || value == 0x0D || value >= 0x20
        })
    }

    private func addString(_ content: String, path: String, to archive: Archive, compress: Bool = true) throws {
        try addData(Data(content.utf8), path: path, to: archive, compress: compress)
    }

    private func addData(_ data: Data, path: String, to archive: Archive, compress: Bool = true) throws {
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
        stripIllegalXMLControlChars(text)
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
