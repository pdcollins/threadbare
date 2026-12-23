import Foundation

/// Uses the free, unauthenticated Algolia HN Search API for:
/// 1. Single-request full nested comment tree downloads (`/items/:id`), reordered using
///    official Firebase `kids` rankings so display order matches `news.ycombinator.com`
/// 2. Full-text historical search (`/search`, `/search_by_date`)
public actor AlgoliaHNClient {
    private let baseURL = URL(string: "https://hn.algolia.com/api/v1")!
    private let firebaseBaseURL = URL(string: "https://hacker-news.firebaseio.com/v0")!
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// Fetches the entire nested comment tree (up to `maxComments`, default 10,000) in one Algolia request,
    /// aligns top-level & branch ordering with official Firebase HN `kids` ranking order, and flattens in DFS order.
    public func fetchCommentTree(
        storyID: Int,
        maxComments: Int = 10_000,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsConstrainedNetworkAccess: Bool = true
    ) async throws -> [Comment] {
        async let algoliaRoot = fetchAlgoliaItemTree(
            storyID: storyID,
            allowsExpensive: allowsExpensiveNetworkAccess,
            allowsConstrained: allowsConstrainedNetworkAccess
        )
        async let rootKidsOrder = fetchFirebaseKidsOrder(
            itemID: storyID,
            allowsExpensive: allowsExpensiveNetworkAccess,
            allowsConstrained: allowsConstrainedNetworkAccess
        )

        let root = try await algoliaRoot
        var kidsByParentID: [Int: [Int]] = [:]
        if let rootKids = await rootKidsOrder {
            kidsByParentID[storyID] = rootKids
        }

        // Also fetch Firebase `kids` ranking order for top-level comments that have multiple replies
        let branchParentIDs = (root.children ?? [])
            .filter { ($0.children?.count ?? 0) >= 2 }
            .prefix(50)
            .map(\.id)
        if !branchParentIDs.isEmpty {
            let branchOrders = await fetchFirebaseKidsOrdersBatch(
                itemIDs: Array(branchParentIDs),
                allowsExpensive: allowsExpensiveNetworkAccess,
                allowsConstrained: allowsConstrainedNetworkAccess
            )
            for (parentID, kids) in branchOrders {
                kidsByParentID[parentID] = kids
            }
        }

        return Self.flattenCommentTree(
            root: root,
            storyID: storyID,
            kidsOrderByParentID: kidsByParentID,
            maxComments: maxComments
        )
    }

    /// Reorders Algolia children arrays using official HN Firebase `kids` indices so display order matches the website.
    static func orderedChildren(
        _ children: [AlgoliaItemDTO],
        firebaseKidsOrder: [Int]?
    ) -> [AlgoliaItemDTO] {
        guard let firebaseKidsOrder, !firebaseKidsOrder.isEmpty, children.count > 1 else {
            return children
        }
        var rankByID: [Int: Int] = [:]
        rankByID.reserveCapacity(firebaseKidsOrder.count)
        for (idx, kidID) in firebaseKidsOrder.enumerated() {
            rankByID[kidID] = idx
        }
        return children.enumerated().sorted { lhs, rhs in
            let leftRank = rankByID[lhs.element.id] ?? (firebaseKidsOrder.count + lhs.offset)
            let rightRank = rankByID[rhs.element.id] ?? (firebaseKidsOrder.count + rhs.offset)
            return leftRank < rightRank
        }.map(\.element)
    }

    static func flattenCommentTree(
        root: AlgoliaItemDTO,
        storyID: Int,
        kidsOrderByParentID: [Int: [Int]],
        maxComments: Int
    ) -> [Comment] {
        var flattened: [Comment] = []
        flattened.reserveCapacity(min(maxComments, 500))

        func visit(_ node: AlgoliaItemDTO, depth: Int) {
            guard flattened.count < maxComments else { return }
            let rawChildren = node.children ?? []
            let sortedChildren = orderedChildren(rawChildren, firebaseKidsOrder: kidsOrderByParentID[node.id])

            if let text = node.text, !text.isEmpty {
                flattened.append(Comment(
                    id: node.id,
                    storyID: storyID,
                    parentID: node.parentID,
                    author: node.author ?? "[deleted]",
                    textHTML: text,
                    createdAt: Date(timeIntervalSince1970: TimeInterval(node.createdAtEpoch ?? 0)),
                    depth: depth,
                    sortOrder: flattened.count
                ))
            } else if !sortedChildren.isEmpty {
                flattened.append(Comment(
                    id: node.id,
                    storyID: storyID,
                    parentID: node.parentID,
                    author: "[deleted]",
                    textHTML: "[deleted]",
                    createdAt: Date(timeIntervalSince1970: TimeInterval(node.createdAtEpoch ?? 0)),
                    depth: depth,
                    sortOrder: flattened.count,
                    isDeleted: true
                ))
            }
            for child in sortedChildren {
                visit(child, depth: depth + 1)
            }
        }

        let topLevel = orderedChildren(root.children ?? [], firebaseKidsOrder: kidsOrderByParentID[storyID])
        for comment in topLevel {
            visit(comment, depth: 0)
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

private extension AlgoliaHNClient {
    func fetchAlgoliaItemTree(
        storyID: Int,
        allowsExpensive: Bool,
        allowsConstrained: Bool
    ) async throws -> AlgoliaItemDTO {
        let url = baseURL.appendingPathComponent("items/\(storyID)")
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.allowsExpensiveNetworkAccess = allowsExpensive
        request.allowsConstrainedNetworkAccess = allowsConstrained
        let (data, _) = try await session.data(for: request)
        return try JSONDecoder().decode(AlgoliaItemDTO.self, from: data)
    }

    func fetchFirebaseKidsOrder(
        itemID: Int,
        allowsExpensive: Bool,
        allowsConstrained: Bool
    ) async -> [Int]? {
        let url = firebaseBaseURL.appendingPathComponent("item/\(itemID).json")
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.allowsExpensiveNetworkAccess = allowsExpensive
        request.allowsConstrainedNetworkAccess = allowsConstrained
        guard let (data, _) = try? await session.data(for: request),
              let item = try? JSONDecoder().decode(FirebaseKidsDTO.self, from: data) else {
            return nil
        }
        return item.kids
    }

    func fetchFirebaseKidsOrdersBatch(
        itemIDs: [Int],
        allowsExpensive: Bool,
        allowsConstrained: Bool
    ) async -> [Int: [Int]] {
        var orders: [Int: [Int]] = [:]
        await withTaskGroup(of: (Int, [Int]?).self) { group in
            var iterator = itemIDs.makeIterator()
            for _ in 0..<12 {
                if let nextID = iterator.next() {
                    group.addTask {
                        (nextID, await self.fetchFirebaseKidsOrder(
                            itemID: nextID,
                            allowsExpensive: allowsExpensive,
                            allowsConstrained: allowsConstrained
                        ))
                    }
                }
            }
            while let (parentID, kids) = await group.next() {
                if let kids, !kids.isEmpty {
                    orders[parentID] = kids
                }
                if let nextID = iterator.next() {
                    group.addTask {
                        (nextID, await self.fetchFirebaseKidsOrder(
                            itemID: nextID,
                            allowsExpensive: allowsExpensive,
                            allowsConstrained: allowsConstrained
                        ))
                    }
                }
            }
        }
        return orders
    }
}

private struct FirebaseKidsDTO: Decodable {
    let kids: [Int]?
}

struct AlgoliaItemDTO: Decodable, Sendable {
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
