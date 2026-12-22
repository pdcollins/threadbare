import Foundation

/// Uses the free, unauthenticated Algolia HN Search API for:
/// 1. Single-request full nested comment tree downloads (`/items/:id`)
/// 2. Full-text historical search (`/search`, `/search_by_date`)
public actor AlgoliaHNClient {
    private let baseURL = URL(string: "https://hn.algolia.com/api/v1")!
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// Fetches the entire nested comment tree for a story in one HTTP request
    /// and flattens it in DFS display order with explicit `depth` values.
    public func fetchCommentTree(
        storyID: Int,
        maxComments: Int = 500,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsConstrainedNetworkAccess: Bool = true
    ) async throws -> [Comment] {
        let url = baseURL.appendingPathComponent("items/\(storyID)")
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        request.allowsConstrainedNetworkAccess = allowsConstrainedNetworkAccess
        let (data, _) = try await session.data(for: request)
        let root = try JSONDecoder().decode(AlgoliaItemDTO.self, from: data)

        var flattened: [Comment] = []
        flattened.reserveCapacity(min(maxComments, 200))

        func visit(_ node: AlgoliaItemDTO, depth: Int) {
            guard flattened.count < maxComments else { return }
            let children = node.children ?? []
            if let text = node.text, !text.isEmpty {
                let comment = Comment(
                    id: node.id,
                    storyID: storyID,
                    parentID: node.parentID,
                    author: node.author ?? "[deleted]",
                    textHTML: text,
                    createdAt: Date(timeIntervalSince1970: TimeInterval(node.createdAtEpoch ?? 0)),
                    depth: depth,
                    sortOrder: flattened.count
                )
                flattened.append(comment)
            } else if !children.isEmpty {
                let placeholder = Comment(
                    id: node.id,
                    storyID: storyID,
                    parentID: node.parentID,
                    author: "[deleted]",
                    textHTML: "[deleted]",
                    createdAt: Date(timeIntervalSince1970: TimeInterval(node.createdAtEpoch ?? 0)),
                    depth: depth,
                    sortOrder: flattened.count,
                    isDeleted: true
                )
                flattened.append(placeholder)
            }
            for child in children {
                visit(child, depth: depth + 1)
            }
        }

        for topLevel in root.children ?? [] {
            visit(topLevel, depth: 0)
        }
        return flattened
    }

    public func searchStories(
        query: String,
        byDate: Bool = false,
        page: Int = 0,
        hitsPerPage: Int = 30
    ) async throws -> [Story] {
        let path = byDate ? "search_by_date" : "search"
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "tags", value: "story"),
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "hitsPerPage", value: String(hitsPerPage))
        ]
        let (data, _) = try await session.data(from: components.url!)
        let response = try JSONDecoder().decode(AlgoliaSearchResponseDTO.self, from: data)
        return response.hits.compactMap { hit in
            guard let id = Int(hit.objectID), let title = hit.title else { return nil }
            let sanitizedURL = hit.url.flatMap(URL.init(string:)).map(URLSanitizer.sanitize)
            return Story(
                id: id,
                title: title,
                url: sanitizedURL,
                textHTML: hit.storyText,
                author: hit.author ?? "[unknown]",
                score: hit.points ?? 0,
                commentCount: hit.numComments ?? 0,
                createdAt: Date(timeIntervalSince1970: TimeInterval(hit.createdAtEpoch ?? 0))
            )
        }
    }
}

private struct AlgoliaItemDTO: Decodable {
    let id: Int
    let parentID: Int?
    let author: String?
    let text: String?
    let createdAtEpoch: Int?
    let children: [AlgoliaItemDTO]?

    enum CodingKeys: String, CodingKey {
        case id, author, text, children
        case parentID = "parent_id"
        case createdAtEpoch = "created_at_i"
    }
}

private struct AlgoliaSearchResponseDTO: Decodable {
    let hits: [AlgoliaHitDTO]
}

private struct AlgoliaHitDTO: Decodable {
    let objectID: String
    let title: String?
    let url: String?
    let storyText: String?
    let author: String?
    let points: Int?
    let numComments: Int?
    let createdAtEpoch: Int?

    enum CodingKeys: String, CodingKey {
        case objectID, title, url, author, points
        case storyText = "story_text"
        case numComments = "num_comments"
        case createdAtEpoch = "created_at_i"
    }
}
