import Foundation

public enum FeedType: String, CaseIterable, Codable, Sendable, Identifiable {
    case top
    case best
    case new
    case ask
    case show
    case jobs

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .top: "Top"
        case .best: "Best"
        case .new: "New"
        case .ask: "Ask"
        case .show: "Show"
        case .jobs: "Jobs"
        }
    }

    public var firebaseEndpoint: String {
        switch self {
        case .top: "topstories"
        case .best: "beststories"
        case .new: "newstories"
        case .ask: "askstories"
        case .show: "showstories"
        case .jobs: "jobstories"
        }
    }
}

public enum OfflineStatus: String, Codable, Sendable, Equatable {
    case notDownloaded
    case downloading
    case stagedPendingProcessing
    case readerCached
    case webArchiveCached
    case webArchiveOnly
    case pdfCached
    case commentsOnlyPaywalled
    case failed

    public var badgeLabel: String {
        switch self {
        case .notDownloaded: "Online"
        case .downloading: "Saving..."
        case .stagedPendingProcessing: "Downloaded"
        case .readerCached: "Offline Reader"
        case .webArchiveCached: "Full Page"
        case .webArchiveOnly: "Web Only"
        case .pdfCached: "Offline PDF"
        case .commentsOnlyPaywalled: "Comments Only"
        case .failed: "Retry"
        }
    }

    public var isAvailableOffline: Bool {
        switch self {
        case .stagedPendingProcessing, .readerCached, .webArchiveCached, .webArchiveOnly, .pdfCached, .commentsOnlyPaywalled:
            return true
        case .notDownloaded, .downloading, .failed:
            return false
        }
    }
}

public struct Story: Identifiable, Codable, Sendable, Hashable {
    public let id: Int
    public let title: String
    public let url: URL?
    public let textHTML: String?
    public let author: String
    public let score: Int
    public let commentCount: Int
    public let createdAt: Date
    public var feedTypes: Set<FeedType>
    public var isRead: Bool
    public var isBookmarked: Bool
    public var offlineStatus: OfflineStatus
    public var lastKnownCommentCount: Int

    /// True for non-Hacker-News links saved via Share Extension or In-App Link Reader
    /// (`URLSanitizer.stableSyntheticID` produces IDs in `100_000_000...899_999_999`).
    public var isExternalLinkPost: Bool {
        id >= 100_000_000
    }

    public var domain: String? {
        url?.host?.replacingOccurrences(of: "^www\\.", with: "", options: [.regularExpression, .caseInsensitive])
    }

    public var hackerNewsWebURL: URL {
        URL(string: "https://news.ycombinator.com/item?id=\(id)")!
    }

    public init(
        id: Int,
        title: String,
        url: URL? = nil,
        textHTML: String? = nil,
        author: String,
        score: Int,
        commentCount: Int,
        createdAt: Date,
        feedTypes: Set<FeedType> = [],
        isRead: Bool = false,
        isBookmarked: Bool = false,
        offlineStatus: OfflineStatus = .notDownloaded,
        lastKnownCommentCount: Int = 0
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.textHTML = textHTML
        self.author = author
        self.score = score
        self.commentCount = commentCount
        self.createdAt = createdAt
        self.feedTypes = feedTypes
        self.isRead = isRead
        self.isBookmarked = isBookmarked
        self.offlineStatus = offlineStatus
        self.lastKnownCommentCount = lastKnownCommentCount
    }
}

public struct Comment: Identifiable, Codable, Sendable, Hashable {
    public let id: Int
    public let storyID: Int
    public let parentID: Int?
    public let author: String
    public let textHTML: String
    public let createdAt: Date
    public let depth: Int
    public let sortOrder: Int
    public let isDeleted: Bool

    public init(
        id: Int,
        storyID: Int,
        parentID: Int?,
        author: String,
        textHTML: String,
        createdAt: Date,
        depth: Int,
        sortOrder: Int,
        isDeleted: Bool = false
    ) {
        self.id = id
        self.storyID = storyID
        self.parentID = parentID
        self.author = author
        self.textHTML = textHTML
        self.createdAt = createdAt
        self.depth = depth
        self.sortOrder = sortOrder
        self.isDeleted = isDeleted
    }
}

public struct ArchivedArticle: Codable, Sendable, Equatable {
    public let storyID: Int
    public let sourceURL: URL
    public let extractedTitle: String
    public let byline: String?
    public let excerpt: String?
    public let readerHTMLPath: String?
    public let webArchivePath: String?
    public let pdfPath: String?
    public let plainText: String
    public let estimatedReadingMinutes: Int
    public let byteSize: Int64
    public let archivedAt: Date
    public let lastAccessedAt: Date

    public init(
        storyID: Int,
        sourceURL: URL,
        extractedTitle: String,
        byline: String? = nil,
        excerpt: String? = nil,
        readerHTMLPath: String? = nil,
        webArchivePath: String? = nil,
        pdfPath: String? = nil,
        plainText: String,
        estimatedReadingMinutes: Int,
        byteSize: Int64,
        archivedAt: Date = .now,
        lastAccessedAt: Date = .now
    ) {
        self.storyID = storyID
        self.sourceURL = sourceURL
        self.extractedTitle = extractedTitle
        self.byline = byline
        self.excerpt = excerpt
        self.readerHTMLPath = readerHTMLPath
        self.webArchivePath = webArchivePath
        self.pdfPath = pdfPath
        self.plainText = plainText
        self.estimatedReadingMinutes = estimatedReadingMinutes
        self.byteSize = byteSize
        self.archivedAt = archivedAt
        self.lastAccessedAt = lastAccessedAt
    }
}

public struct ReadingHighlight: Identifiable, Codable, Sendable, Hashable {
    public let id: UUID
    public let storyID: Int
    public let quotedText: String
    public var note: String?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        storyID: Int,
        quotedText: String,
        note: String? = nil,
        createdAt: Date = .now
    ) {
        self.id = id
        self.storyID = storyID
        self.quotedText = quotedText
        self.note = note
        self.createdAt = createdAt
    }
}
