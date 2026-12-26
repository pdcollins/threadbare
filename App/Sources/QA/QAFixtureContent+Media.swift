#if DEBUG
import Foundation
import HNCore
import UIKit

extension QAFixtureContent {
    static func makeFlagshipReaderHTML() -> String {
        """
        <figure>
          <img src="hero.png" alt="Offline-First SQLite Architecture Overview" />
          <figcaption>Figure 1: Two-phase offline pipeline decoupling network capture from local formatting.</figcaption>
        </figure>
        <p>Reliable offline reading starts with separating raw network capture from presentation formatting. When SQLite runs in WAL mode alongside an excluded file cache, readers stay fast even with zero cellular signal.</p>
        <h2>Core Architecture Principles</h2>
        <p>Every archived post stores a deterministic reader document alongside its local full-resolution imagery. This architecture ensures zero layout shifts when switching between standard iPhone and unfolded iPhone Duo views.</p>
        <pre><code>PRAGMA journal_mode = WAL;
        PRAGMA foreign_keys = ON;
        -- FTS5 indexes titles, reader prose, and comment trees locally.</code></pre>
        <p>Typography updates inject CSS directly into the warm WebView pool so font size, line height, sepia, and true black OLED themes respond instantly without losing your scroll position.</p>
        <figure>
          <img src="diagram.png" alt="Warm WebView Pool LRU Cache Diagram" />
          <figcaption>Figure 2: Warm WebView pool preserves scroll offsets across fold and unfold transitions.</figcaption>
        </figure>
        <h2>Long-Form Verification Section</h2>
        <p>Scrollable content allows testing reading progress indicators, find-in-page navigation across multiple matches of the word architecture, inline highlight restoration, and bottom mini-player clearance.</p>
        <p>Paragraph 6: Offline software respects user attention by refusing to introduce third-party trackers, analytics SDKs, or surprise network stalls mid-flight.</p>
        <p>Paragraph 7: Local backups serialize bookmarks, read history, highlights, and muted domains into a portable JSON archive for complete ownership.</p>
        <p>Paragraph 8: Combined with on-device speech synthesis, the same clean prose powers seamless hands-free listening with live follow-along transcripts.</p>
        """
    }

    static func makeFlagshipPlainText() -> String {
        """
        Reliable offline reading starts with separating raw network capture from presentation formatting. When SQLite runs in WAL mode alongside an excluded file cache, readers stay fast even with zero cellular signal.

        Core Architecture Principles. Every archived post stores a deterministic reader document alongside its local full-resolution imagery. This architecture ensures zero layout shifts when switching between standard iPhone and unfolded iPhone Duo views.

        Typography updates inject CSS directly into the warm WebView pool so font size, line height, sepia, and true black OLED themes respond instantly without losing your scroll position.

        Scrollable content allows testing reading progress indicators, find-in-page navigation across multiple matches of the word architecture, inline highlight restoration, and bottom mini-player clearance.
        """
    }

    static func makeFlagshipWebFallbackHTML() -> String {
        """
        <!DOCTYPE html>
        <html lang="en">
        <head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1.0">
        <title>Offline-First SQLite Architecture — Web View</title>
        <style>body{font-family:-apple-system,sans-serif;max-width:680px;margin:24px auto;padding:0 18px;line-height:1.6;}</style>
        </head>
        <body>
          <h1>Designing Offline-First SQLite Architecture on iOS (Web View)</h1>
          <p>This static offline web fallback confirms Reader ↔ Web mode switching renders cleanly without network access.</p>
          <p>Searchable keyword check: architecture and SQLite WAL verification.</p>
        </body>
        </html>
        """
    }

    static func makeComments(referenceDate: Date = .now) -> [Int: [Comment]] {
        let sid = QAFixtureIDs.flagshipReader
        let flagshipComments: [Comment] = [
            Comment(id: 910_001, storyID: sid, parentID: nil, author: "alice_db", textHTML: "<p>WAL mode plus FTS5 has been rock solid in our shipping iOS app. Especially when paired with atomic disk writes for images.</p>", createdAt: referenceDate.addingTimeInterval(-5_400), depth: 0, sortOrder: 0),
            Comment(id: 910_002, storyID: sid, parentID: 910_001, author: "pat_systems", textHTML: "<p>Author here! Yes, separating Phase 1 download from Phase 2 formatting was the biggest reliability win for airplane mode.</p>", createdAt: referenceDate.addingTimeInterval(-5_000), depth: 1, sortOrder: 1),
            Comment(id: 910_003, storyID: sid, parentID: 910_002, author: "bob_ios", textHTML: "<p>Related discussion over in <a href=\"https://news.ycombinator.com/item?id=900103\">Ask HN Swift 6 caching thread</a> and the <a href=\"https://example.com/sqlite-wal-guide\">SQLite WAL Guide</a>.</p>", createdAt: referenceDate.addingTimeInterval(-4_600), depth: 2, sortOrder: 2),
            Comment(id: 910_004, storyID: sid, parentID: 910_003, author: "carol_perf", textHTML: "<p>Deeply nested reply at depth 3 verifying indentation bars and thread collapse counts.</p>", createdAt: referenceDate.addingTimeInterval(-4_200), depth: 3, sortOrder: 3),
            Comment(id: 910_005, storyID: sid, parentID: 910_004, author: "[deleted]", textHTML: "[deleted]", createdAt: referenceDate.addingTimeInterval(-3_900), depth: 4, sortOrder: 4, isDeleted: true),
            Comment(id: 910_006, storyID: sid, parentID: nil, author: "dave_type", textHTML: "<p>The bundled Atkinson Hyperlegible and OpenDyslexic fonts make long technical articles noticeably easier to scan.</p>", createdAt: referenceDate.addingTimeInterval(-3_600), depth: 0, sortOrder: 5),
            Comment(id: 910_007, storyID: sid, parentID: 910_006, author: "eve_duo", textHTML: "<p>On iPhone Duo unfolded in landscape, swapping the floating comment drawer between left and right feels natural.</p>", createdAt: referenceDate.addingTimeInterval(-3_200), depth: 1, sortOrder: 6),
            Comment(id: 910_008, storyID: sid, parentID: nil, author: "frank_audio", textHTML: "<p>Hands-free comment narration with <code>CommentSpeechFormatter</code> is great for commuting.</p>", createdAt: referenceDate.addingTimeInterval(-2_800), depth: 0, sortOrder: 7),
            Comment(id: 910_009, storyID: sid, parentID: nil, author: "grace_sec", textHTML: "<p>Zero trackers and non-persistent WKWebView data stores should be table stakes for offline readers.</p>", createdAt: referenceDate.addingTimeInterval(-2_400), depth: 0, sortOrder: 8),
            Comment(id: 910_010, storyID: sid, parentID: nil, author: "henry_qa", textHTML: "<p>Final top-level comment to verify Next Thread jumping and bottom scroll clearance above the audio mini-player.</p>", createdAt: referenceDate.addingTimeInterval(-1_800), depth: 0, sortOrder: 9)
        ]

        return [
            sid: flagshipComments,
            QAFixtureIDs.nativePDF: [
                Comment(id: 910_101, storyID: QAFixtureIDs.nativePDF, parentID: nil, author: "pdf_fan", textHTML: "<p>Native PDFKit rendering with persisted last-read page is ideal for RFCs and arXiv papers.</p>", createdAt: referenceDate.addingTimeInterval(-2_000), depth: 0, sortOrder: 0)
            ],
            QAFixtureIDs.askWithEmbeddedLink: [
                Comment(id: 910_201, storyID: QAFixtureIDs.askWithEmbeddedLink, parentID: nil, author: "swift_eng", textHTML: "<p>Keep storage exclusion flags set on your media cache folder so iCloud backups stay lean.</p>", createdAt: referenceDate.addingTimeInterval(-1_500), depth: 0, sortOrder: 0)
            ],
            QAFixtureIDs.discussionOnly: [
                Comment(id: 910_301, storyID: QAFixtureIDs.discussionOnly, parentID: nil, author: "hn_reader", textHTML: "<p>Discussion-only posts should make jumping straight into comments effortless.</p>", createdAt: referenceDate.addingTimeInterval(-1_200), depth: 0, sortOrder: 0),
                Comment(id: 910_302, storyID: QAFixtureIDs.discussionOnly, parentID: 910_301, author: "hn_founder", textHTML: "<p>Agreed—and the OP badge makes author replies easy to spot.</p>", createdAt: referenceDate.addingTimeInterval(-900), depth: 1, sortOrder: 1)
            ],
            QAFixtureIDs.paywalled: [
                Comment(id: 910_401, storyID: QAFixtureIDs.paywalled, parentID: nil, author: "reader_two", textHTML: "<p>Even when a site blocks extraction, having the Hacker News discussion offline is still super useful.</p>", createdAt: referenceDate.addingTimeInterval(-1_000), depth: 0, sortOrder: 0)
            ],
            QAFixtureIDs.unsupportedSocial: [
                Comment(id: 910_501, storyID: QAFixtureIDs.unsupportedSocial, parentID: nil, author: "hw_fan", textHTML: "<p>Great teardown photos—nice that Threadbare clearly explains why Instagram opens in the browser.</p>", createdAt: referenceDate.addingTimeInterval(-950), depth: 0, sortOrder: 0)
            ]
        ]
    }

    static func makeSamplePNG(title: String, accent: UIColor) -> Data {
        let size = CGSize(width: 960, height: 540)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.pngData { context in
            UIColor.systemGray6.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            accent.withAlphaComponent(0.18).setFill()
            let card = CGRect(x: 48, y: 48, width: size.width - 96, height: size.height - 96)
            UIBezierPath(roundedRect: card, cornerRadius: 28).fill()
            accent.setStroke()
            let border = UIBezierPath(roundedRect: card, cornerRadius: 28)
            border.lineWidth = 4
            border.stroke()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 38, weight: .bold),
                .foregroundColor: UIColor.label
            ]
            (title as NSString).draw(in: card.insetBy(dx: 40, dy: 180), withAttributes: attrs)
        }
    }

    static func makeSamplePDF() -> Data {
        let pageBounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let renderer = UIGraphicsPDFRenderer(bounds: pageBounds)
        return renderer.pdfData { context in
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.boldSystemFont(ofSize: 22),
                .foregroundColor: UIColor.black
            ]
            let bodyAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 14),
                .foregroundColor: UIColor.darkGray
            ]
            for page in 1...3 {
                context.beginPage()
                ("Threadbare Deterministic QA PDF — Page \(page) of 3" as NSString)
                    .draw(at: CGPoint(x: 48, y: 56), withAttributes: titleAttrs)
                let body = """
                Page \(page) verification text for Threadbare PDFKitView QA.

                This document verifies native offline PDF rendering, continuous vertical scrolling,
                persisted last-read page restoration, and PDF Find-in-Page matching for keywords
                such as architecture and deterministic typography.
                """
                (body as NSString).draw(in: CGRect(x: 48, y: 112, width: 516, height: 600), withAttributes: bodyAttrs)
            }
        }
    }
}
#endif
