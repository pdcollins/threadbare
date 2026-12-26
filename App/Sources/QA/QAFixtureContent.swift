#if DEBUG
import Foundation
import HNCore
import UIKit

enum QAFixtureIDs {
    static let flagshipReader = 900_101
    static let nativePDF = 900_102
    static let askWithEmbeddedLink = 900_103
    static let discussionOnly = 900_104
    static let paywalled = 900_105
    static let unsupportedSocial = 900_106
    static let oversizedPDF = 900_107
    static let webOnlyPartial = 900_108
    static let stagedProcessing = 900_109
    static let uncachedOnline = 900_110
    static let embeddedLinkURL = URL(string: "https://example.com/sqlite-wal-guide")!
}

private struct AdditionalStorySpec {
    let id: Int
    let title: String
    let urlString: String
    let author: String
    let feeds: Set<FeedType>
    let isRead: Bool
    let isBookmarked: Bool
    let status: OfflineStatus
}

enum QAFixtureContent {
    static func makeStories(referenceDate: Date = .now) -> [Story] {
        makePrimaryStories(referenceDate: referenceDate)
            + makeEdgeCaseStories(referenceDate: referenceDate)
            + makeAdditionalFeedStories(referenceDate: referenceDate)
    }

    private static func makePrimaryStories(referenceDate: Date) -> [Story] {
        let askHTML = """
        <p>We are building an offline reader with WAL SQLite and local media caches.</p>
        <p>Reference write-up: <a href="https://example.com/sqlite-wal-guide">SQLite WAL Guide</a></p>
        <p>What failure modes have bitten you when syncing in the background?</p>
        """
        return [
            Story(
                id: QAFixtureIDs.flagshipReader, title: "Designing Offline-First SQLite Architecture on iOS",
                url: URL(string: "https://systems.example.com/offline-sqlite-ios"), author: "pat_systems",
                score: 482, commentCount: 10, createdAt: referenceDate.addingTimeInterval(-2 * 3_600),
                feedTypes: [.top, .best], isRead: false, isBookmarked: true, offlineStatus: .webArchiveCached, lastKnownCommentCount: 8
            ),
            Story(
                id: QAFixtureIDs.nativePDF, title: "Field Notes on Deterministic PDF Rendering and Typographic Grids [pdf]",
                url: URL(string: "https://papers.example.org/deterministic-pdf-grids.pdf"), author: "type_researcher",
                score: 315, commentCount: 4, createdAt: referenceDate.addingTimeInterval(-3 * 3_600),
                feedTypes: [.top, .best], isRead: false, isBookmarked: false, offlineStatus: .pdfCached, lastKnownCommentCount: 4
            ),
            Story(
                id: QAFixtureIDs.askWithEmbeddedLink, title: "Ask HN: Best practices for offline reading caches in Swift 6?",
                url: nil, textHTML: askHTML, author: "ask_builder", score: 204, commentCount: 4,
                createdAt: referenceDate.addingTimeInterval(-4 * 3_600), feedTypes: [.top, .ask],
                isRead: true, isBookmarked: false, offlineStatus: .readerCached, lastKnownCommentCount: 4
            ),
            Story(
                id: QAFixtureIDs.discussionOnly, title: "Show HN: Threadbare Discussion-Only Post Without External Link",
                url: nil, textHTML: nil, author: "hn_founder", score: 168, commentCount: 3,
                createdAt: referenceDate.addingTimeInterval(-5 * 3_600), feedTypes: [.top, .show],
                isRead: false, isBookmarked: false, offlineStatus: .commentsOnlyPaywalled, lastKnownCommentCount: 3
            ),
            Story(
                id: QAFixtureIDs.paywalled, title: "Inside Modern Publisher Paywalls and Clean Extraction Fallbacks",
                url: URL(string: "https://paywall.example.test/modern-extraction"), author: "media_eng",
                score: 142, commentCount: 2, createdAt: referenceDate.addingTimeInterval(-6 * 3_600),
                feedTypes: [.top, .new], isRead: false, isBookmarked: false, offlineStatus: .commentsOnlyPaywalled, lastKnownCommentCount: 2
            )
        ]
    }

    private static func makeEdgeCaseStories(referenceDate: Date) -> [Story] {
        [
            Story(
                id: QAFixtureIDs.unsupportedSocial, title: "Visual Hardware Teardown Shared on Instagram",
                url: URL(string: "https://www.instagram.com/p/threadbare-qa/"), author: "hw_teardown",
                score: 129, commentCount: 2, createdAt: referenceDate.addingTimeInterval(-7 * 3_600),
                feedTypes: [.top, .new], isRead: false, isBookmarked: false, offlineStatus: .commentsOnlyPaywalled, lastKnownCommentCount: 2
            ),
            Story(
                id: QAFixtureIDs.oversizedPDF, title: "Complete 1989 Spacecraft Telemetry Manual (240 MB Scan) [pdf]",
                url: URL(string: "https://archive.example.org/spacecraft-telemetry-1989.pdf"), author: "orbital_hist",
                score: 118, commentCount: 1, createdAt: referenceDate.addingTimeInterval(-8 * 3_600),
                feedTypes: [.top], isRead: false, isBookmarked: false, offlineStatus: .commentsOnlyPaywalled, lastKnownCommentCount: 1
            ),
            Story(
                id: QAFixtureIDs.webOnlyPartial, title: "Interactive Canvas Benchmark Saved as Web View Only",
                url: URL(string: "https://canvas.example.dev/web-only-demo"), author: "gfx_dev",
                score: 97, commentCount: 1, createdAt: referenceDate.addingTimeInterval(-9 * 3_600),
                feedTypes: [.top], isRead: false, isBookmarked: false, offlineStatus: .webArchiveOnly, lastKnownCommentCount: 1
            ),
            Story(
                id: QAFixtureIDs.stagedProcessing, title: "Two-Phase Background Sync Staged for Offline Formatting",
                url: URL(string: "https://sync.example.dev/two-phase-staged"), author: "bg_worker",
                score: 88, commentCount: 1, createdAt: referenceDate.addingTimeInterval(-10 * 3_600),
                feedTypes: [.top, .new], isRead: false, isBookmarked: false, offlineStatus: .stagedPendingProcessing, lastKnownCommentCount: 1
            ),
            Story(
                id: QAFixtureIDs.uncachedOnline, title: "Hacker News Guidelines and Community Architecture",
                url: URL(string: "https://news.ycombinator.com/newsfaq.html"), author: "dang_qa",
                score: 76, commentCount: 2, createdAt: referenceDate.addingTimeInterval(-11 * 3_600),
                feedTypes: [.top, .new], isRead: false, isBookmarked: false, offlineStatus: .notDownloaded, lastKnownCommentCount: 0
            )
        ]
    }

    private static func makeAdditionalFeedStories(referenceDate: Date) -> [Story] {
        let specs: [AdditionalStorySpec] = [
            AdditionalStorySpec(id: 900_111, title: "Zero-Copy Ring Buffers for Real-Time Audio Narration", urlString: "https://mutable-domain.test/ring-buffers", author: "audio_eng", feeds: [.top, .best], isRead: false, isBookmarked: true, status: .readerCached),
            AdditionalStorySpec(id: 900_112, title: "Why Foldables Change Split-View Ergonomics on Mobile", urlString: "https://mutable-domain.test/foldable-ergonomics", author: "ux_craft", feeds: [.top, .best], isRead: false, isBookmarked: false, status: .readerCached),
            AdditionalStorySpec(id: 900_113, title: "Building Privacy-First Apps With Zero Telemetry", urlString: "https://privacy.example.org/zero-telemetry", author: "priv_advocate", feeds: [.top, .best], isRead: true, isBookmarked: false, status: .readerCached),
            AdditionalStorySpec(id: 900_114, title: "Show HN: Local-First EPUB 3 Exporter in Pure Swift", urlString: "https://epub.example.dev/swift-epub3", author: "bookmaker", feeds: [.top, .show], isRead: false, isBookmarked: false, status: .readerCached),
            AdditionalStorySpec(id: 900_115, title: "Ask HN: Favorite dyslexia-friendly fonts for long-form reading?", urlString: "https://news.ycombinator.com/item?id=900115", author: "reader_fan", feeds: [.top, .ask], isRead: false, isBookmarked: false, status: .notDownloaded),
            AdditionalStorySpec(id: 900_116, title: "Threadbare Labs (YC W26) Is Hiring iOS Systems Engineers", urlString: "https://jobs.example.com/ios-systems", author: "hiring_lead", feeds: [.top, .jobs], isRead: false, isBookmarked: false, status: .notDownloaded),
            AdditionalStorySpec(id: 900_117, title: "WAL Checkpointing Latency Under Heavy FTS5 Indexing", urlString: "https://db.example.dev/wal-fts5", author: "sqlite_core", feeds: [.top, .new], isRead: false, isBookmarked: false, status: .readerCached),
            AdditionalStorySpec(id: 900_118, title: "Designing 120Hz ProMotion Drawers Without Layout Thrash", urlString: "https://ui.example.dev/promotion-drawers", author: "anim_dev", feeds: [.top, .best], isRead: false, isBookmarked: false, status: .notDownloaded),
            AdditionalStorySpec(id: 900_119, title: "Offline WebKit Content Blockers Explained", urlString: "https://webkit.example.org/content-blockers", author: "browser_eng", feeds: [.top, .new], isRead: true, isBookmarked: false, status: .notDownloaded),
            AdditionalStorySpec(id: 900_120, title: "How CoreSpotlight Indexes Local HTML Archives Safely", urlString: "https://apple.example.dev/spotlight-local", author: "index_dev", feeds: [.top], isRead: false, isBookmarked: false, status: .notDownloaded),
            AdditionalStorySpec(id: 900_121, title: "Typography Scales for Outdoor Sunlight Readability", urlString: "https://type.example.design/sunlight-scales", author: "font_nerd", feeds: [.top], isRead: false, isBookmarked: false, status: .notDownloaded),
            AdditionalStorySpec(id: 900_122, title: "Deterministic State Machines for Resilient Mobile Sync", urlString: "https://sync.example.dev/state-machines", author: "dist_sys", feeds: [.top, .best], isRead: false, isBookmarked: false, status: .notDownloaded),
            AdditionalStorySpec(id: 900_123, title: "Show HN: Minimalist Markdown Highlights Exporter", urlString: "https://notes.example.dev/markdown-export", author: "note_taker", feeds: [.top, .show], isRead: false, isBookmarked: false, status: .notDownloaded),
            AdditionalStorySpec(id: 900_124, title: "Comparing Readability Extraction Heuristics Across 10k Pages", urlString: "https://parser.example.org/readability-bench", author: "nlp_eng", feeds: [.top, .new], isRead: false, isBookmarked: false, status: .notDownloaded),
            AdditionalStorySpec(id: 900_125, title: "Memory Budgeting WKWebView Pools on Constrained Devices", urlString: "https://ios.example.dev/wkwebview-pools", author: "perf_eng", feeds: [.top], isRead: false, isBookmarked: false, status: .notDownloaded)
        ]
        return specs.enumerated().map { idx, spec in
            Story(
                id: spec.id, title: spec.title,
                url: spec.id == 900_115 ? nil : URL(string: spec.urlString),
                textHTML: spec.id == 900_115 ? "<p>Which typefaces work best for late-night technical reading?</p>" : nil,
                author: spec.author, score: max(15, 220 - idx * 12), commentCount: max(0, 18 - idx),
                createdAt: referenceDate.addingTimeInterval(TimeInterval(-(12 + idx) * 3_600)),
                feedTypes: spec.feeds, isRead: spec.isRead, isBookmarked: spec.isBookmarked,
                offlineStatus: spec.status, lastKnownCommentCount: max(0, 18 - idx)
            )
        }
    }
}
#endif
