#if DEBUG
import Foundation
import GRDB
import HNCore
import OfflineStorage
import UIKit

extension QAFixtureSeeder {
    static func writeArchiveFilesOnDisk(
        fileStore: ArchiveFileStore,
        referenceDate: Date
    ) -> [(ArchivedArticle, OfflineStatus)] {
        var results: [(ArchivedArticle, OfflineStatus)] = [
            writeFlagshipArchive(fileStore: fileStore, referenceDate: referenceDate),
            writePDFArchive(fileStore: fileStore, referenceDate: referenceDate),
            writeWebOnlyArchive(fileStore: fileStore, referenceDate: referenceDate)
        ]
        writeStagedRawHTML(fileStore: fileStore)
        results.append(contentsOf: writeSecondaryCachedArchives(fileStore: fileStore, referenceDate: referenceDate))
        return results
    }

    static func insertEmbeddedLinkStub(
        fileStore: ArchiveFileStore,
        referenceDate: Date,
        in dbConn: Database
    ) throws {
        let url = QAFixtureIDs.embeddedLinkURL
        let syntheticID = URLSanitizer.stableSyntheticID(for: url)
        let dir = fileStore.storyDirectoryURL(for: syntheticID)
        let html = "<p>SQLite Write-Ahead Logging (WAL) lets readers proceed concurrently with writes without blocking the UI thread.</p><p>This linked article is pre-archived offline for EmbeddedLinksStripView QA.</p>"
        writeBytes(Data(html.utf8), to: dir, name: "reader.html")

        try dbConn.execute(
            sql: """
            INSERT OR REPLACE INTO stories (id, title, url, author, createdAt, feedTypesJSON, offlineStatus)
            VALUES (?, ?, ?, ?, ?, '[]', ?)
            """,
            arguments: [syntheticID, "SQLite WAL Mode Practical Guide", url.absoluteString, "example.com", referenceDate, OfflineStatus.readerCached.rawValue]
        )
        try dbConn.execute(
            sql: """
            INSERT OR REPLACE INTO archives (
                storyID, sourceURL, extractedTitle, byline, excerpt,
                readerHTMLPath, webArchivePath, pdfPath, plainText,
                estimatedReadingMinutes, byteSize, archivedAt, lastAccessedAt
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            arguments: [
                syntheticID, url.absoluteString, "SQLite WAL Mode Practical Guide", "by sqlite_docs",
                "Practical offline caching guide.", "reader.html", nil, nil,
                "SQLite Write-Ahead Logging lets readers proceed concurrently with writes.",
                3, Int64(html.utf8.count), referenceDate, referenceDate
            ]
        )
    }

    private static func writeFlagshipArchive(
        fileStore: ArchiveFileStore,
        referenceDate: Date
    ) -> (ArchivedArticle, OfflineStatus) {
        let dir = fileStore.storyDirectoryURL(for: QAFixtureIDs.flagshipReader)
        let readerHTML = QAFixtureContent.makeFlagshipReaderHTML()
        let webHTML = QAFixtureContent.makeFlagshipWebFallbackHTML()
        let heroPNG = QAFixtureContent.makeSamplePNG(title: "SQLite WAL Offline Pipeline", accent: .systemOrange)
        let diagramPNG = QAFixtureContent.makeSamplePNG(title: "Warm WKWebView Pool LRU", accent: .systemBlue)
        writeBytes(Data(readerHTML.utf8), to: dir, name: "reader.html")
        writeBytes(Data(webHTML.utf8), to: dir, name: "web_fallback.html")
        writeBytes(heroPNG, to: dir, name: "hero.png")
        writeBytes(diagramPNG, to: dir, name: "diagram.png")
        let archive = ArchivedArticle(
            storyID: QAFixtureIDs.flagshipReader,
            sourceURL: URL(string: "https://systems.example.com/offline-sqlite-ios")!,
            extractedTitle: "Designing Offline-First SQLite Architecture on iOS",
            byline: "by pat_systems",
            excerpt: "Separating raw capture from local formatting for zero-hitch offline reading.",
            readerHTMLPath: "reader.html", webArchivePath: "web_fallback.html", pdfPath: nil,
            plainText: QAFixtureContent.makeFlagshipPlainText(),
            estimatedReadingMinutes: 6,
            byteSize: Int64(readerHTML.utf8.count + webHTML.utf8.count + heroPNG.count + diagramPNG.count),
            archivedAt: referenceDate, lastAccessedAt: referenceDate
        )
        return (archive, .webArchiveCached)
    }

    private static func writePDFArchive(
        fileStore: ArchiveFileStore,
        referenceDate: Date
    ) -> (ArchivedArticle, OfflineStatus) {
        let pdfDir = fileStore.storyDirectoryURL(for: QAFixtureIDs.nativePDF)
        let pdfData = QAFixtureContent.makeSamplePDF()
        writeBytes(pdfData, to: pdfDir, name: "article.pdf")
        let archive = ArchivedArticle(
            storyID: QAFixtureIDs.nativePDF,
            sourceURL: URL(string: "https://papers.example.org/deterministic-pdf-grids.pdf")!,
            extractedTitle: "Field Notes on Deterministic PDF Rendering and Typographic Grids",
            byline: "by type_researcher", excerpt: "Three-page native PDF fixture.",
            readerHTMLPath: nil, webArchivePath: nil, pdfPath: "article.pdf",
            plainText: "Threadbare Deterministic QA PDF verification text for architecture and typography.",
            estimatedReadingMinutes: 3, byteSize: Int64(pdfData.count),
            archivedAt: referenceDate, lastAccessedAt: referenceDate
        )
        return (archive, .pdfCached)
    }

    private static func writeWebOnlyArchive(
        fileStore: ArchiveFileStore,
        referenceDate: Date
    ) -> (ArchivedArticle, OfflineStatus) {
        let webOnlyDir = fileStore.storyDirectoryURL(for: QAFixtureIDs.webOnlyPartial)
        let html = """
        <!DOCTYPE html><html><head><meta charset="utf-8"><title>Web Only Demo</title></head>
        <body style="font-family:-apple-system,sans-serif;padding:24px;">
        <h1>Interactive Canvas Benchmark (Offline Web View)</h1>
        <p>Saved offline in Web view only because clean Reader extraction was unavailable.</p>
        </body></html>
        """
        writeBytes(Data(html.utf8), to: webOnlyDir, name: "web_fallback.html")
        let archive = ArchivedArticle(
            storyID: QAFixtureIDs.webOnlyPartial,
            sourceURL: URL(string: "https://canvas.example.dev/web-only-demo")!,
            extractedTitle: "Interactive Canvas Benchmark Saved as Web View Only",
            byline: nil, excerpt: nil, readerHTMLPath: nil, webArchivePath: "web_fallback.html", pdfPath: nil,
            plainText: "", estimatedReadingMinutes: 2, byteSize: Int64(html.utf8.count),
            archivedAt: referenceDate, lastAccessedAt: referenceDate
        )
        return (archive, .webArchiveOnly)
    }

    private static func writeStagedRawHTML(fileStore: ArchiveFileStore) {
        let stagedDir = fileStore.storyDirectoryURL(for: QAFixtureIDs.stagedProcessing)
        let html = "<!DOCTYPE html><html><body><h1>Staged Raw HTML Preview</h1><p>Downloaded raw payload waiting to format.</p></body></html>"
        writeBytes(Data(html.utf8), to: stagedDir, name: "raw.html")
    }

    private static func writeSecondaryCachedArchives(
        fileStore: ArchiveFileStore,
        referenceDate: Date
    ) -> [(ArchivedArticle, OfflineStatus)] {
        [900_111, 900_112, 900_113, 900_114, 900_117].map { storyID in
            let dir = fileStore.storyDirectoryURL(for: storyID)
            let html = "<p>Offline cached article body for QA fixture story #\(storyID). Designed for fast filtering, search, audio queue, and batch operations.</p>"
            writeBytes(Data(html.utf8), to: dir, name: "reader.html")
            let archive = ArchivedArticle(
                storyID: storyID,
                sourceURL: URL(string: "https://example.com/story/\(storyID)")!,
                extractedTitle: "QA Fixture Story #\(storyID)",
                byline: "by qa_author", excerpt: "Cached fixture article.",
                readerHTMLPath: "reader.html", webArchivePath: nil, pdfPath: nil,
                plainText: "Offline cached article body for QA fixture story \(storyID).",
                estimatedReadingMinutes: 4, byteSize: Int64(html.utf8.count),
                archivedAt: referenceDate, lastAccessedAt: referenceDate
            )
            return (archive, .readerCached)
        }
    }

    private static func writeBytes(_ data: Data, to directory: URL, name: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appendingPathComponent(name), options: .atomic)
    }
}
#endif
