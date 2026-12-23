import Foundation

public struct ResolvedHNItem: Sendable {
    public let story: Story
    public let linkedCommentID: Int?
}

public actor FirebaseHNClient {
    private let baseURL = URL(string: "https://hacker-news.firebaseio.com/v0")!
    private let session: URLSession
    private let maxConcurrentRequests: Int

    public init(session: URLSession = .shared, maxConcurrentRequests: Int = 12) {
        self.session = session
        self.maxConcurrentRequests = maxConcurrentRequests
    }

    public func fetchStoryIDs(
        for feed: FeedType,
        limit: Int = 100,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsConstrainedNetworkAccess: Bool = true
    ) async throws -> [Int] {
        let url = baseURL.appendingPathComponent("\(feed.firebaseEndpoint).json")
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        request.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
        let (data, _) = try await session.data(for: request)
        let ids = try JSONDecoder().decode([Int].self, from: data)
        return Array(ids.prefix(limit))
    }

    public func fetchStories(
        ids: [Int],
        feed: FeedType,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsConstrainedNetworkAccess: Bool = true
    ) async throws -> [Story] {
        var results: [Int: Story] = [:]

        for chunk in ids.chunked(into: maxConcurrentRequests) {
            try await withThrowingTaskGroup(of: Story?.self) { group in
                for id in chunk {
                    group.addTask {
                        try await self.fetchStory(
                            id: id,
                            feed: feed,
                            allowsExpensiveNetworkAccess: allowsExpensiveNetworkAccess,
                            allowsConstrainedNetworkAccess: allowsConstrainedNetworkAccess
                        )
                    }
                }
                for try await story in group {
                    if let story { results[story.id] = story }
                }
            }
        }

        // Preserve Firebase ranking order
        return ids.compactMap { results[$0] }
    }

    public func fetchStory(
        id: Int,
        feed: FeedType,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsConstrainedNetworkAccess: Bool = true
    ) async throws -> Story? {
        let url = baseURL.appendingPathComponent("item/\(id).json")
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        request.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
        let (data, _) = try await session.data(for: request)
        // Firebase returns literal "null" for deleted/missing items
        if data == Data("null".utf8) { return nil }
        let raw = try JSONDecoder().decode(FirebaseItemDTO.self, from: data)
        guard raw.deleted != true, raw.dead != true, let title = raw.title else { return nil }
        let sanitizedURL = raw.url.flatMap(URL.init(string:)).map(URLSanitizer.sanitize)
        return Story(
            id: raw.id,
            title: title,
            url: sanitizedURL,
            textHTML: raw.text,
            author: raw.author ?? "[unknown]",
            score: raw.score ?? 0,
            commentCount: raw.descendants ?? 0,
            createdAt: Date(timeIntervalSince1970: TimeInterval(raw.time ?? 0)),
            feedTypes: [feed]
        )
    }

    /// Resolves any HN item ID — whether it points directly to a story OR to a nested comment —
    /// by walking `parent` links up to the root story and returning the linked comment ID if applicable.
    public func fetchStoryResolvingComment(
        id: Int,
        feed: FeedType = .top,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsConstrainedNetworkAccess: Bool = true
    ) async throws -> ResolvedHNItem? {
        var currentID = id
        var visited = Set<Int>()
        for hop in 0..<25 {
            guard visited.insert(currentID).inserted else { return nil }
            guard let raw = try await fetchRawItem(
                id: currentID,
                allowsExpensive: allowsExpensiveNetworkAccess,
                allowsConstrained: allowsConstrainedNetworkAccess
            ) else { return nil }
            if let title = raw.title, raw.deleted != true, raw.dead != true {
                let sanitizedURL = raw.url.flatMap(URL.init(string:)).map(URLSanitizer.sanitize)
                let story = Story(
                    id: raw.id,
                    title: title,
                    url: sanitizedURL,
                    textHTML: raw.text,
                    author: raw.author ?? "[unknown]",
                    score: raw.score ?? 0,
                    commentCount: raw.descendants ?? 0,
                    createdAt: Date(timeIntervalSince1970: TimeInterval(raw.time ?? 0)),
                    feedTypes: [feed]
                )
                return ResolvedHNItem(story: story, linkedCommentID: hop > 0 ? id : nil)
            }
            guard let parentID = raw.parent else { return nil }
            currentID = parentID
        }
        return nil
    }

    private func fetchRawItem(
        id: Int,
        allowsExpensive: Bool,
        allowsConstrained: Bool
    ) async throws -> FirebaseItemDTO? {
        let url = baseURL.appendingPathComponent("item/\(id).json")
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.allowsExpensiveNetworkAccess = allowsExpensive
        request.allowsConstrainedNetworkAccess = allowsConstrained
        let (data, _) = try await session.data(for: request)
        if data == Data("null".utf8) { return nil }
        return try JSONDecoder().decode(FirebaseItemDTO.self, from: data)
    }
}

private struct FirebaseItemDTO: Decodable {
    let id: Int
    let parent: Int?
    let title: String?
    let url: String?
    let text: String?
    let author: String?
    let score: Int?
    let descendants: Int?
    let time: Int?
    let deleted: Bool?
    let dead: Bool?

    enum CodingKeys: String, CodingKey {
        case id, parent, title, url, text, score, descendants, time, deleted, dead
        case author = "by"
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: Swift.max(1, size)).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
