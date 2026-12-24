import Foundation

/// Uses the free, unauthenticated Algolia HN Search API paired with official Firebase HN `kids`
/// ranking arrays so displayed comment order matches `news.ycombinator.com` across all thread depths.
public actor AlgoliaHNClient {
    private let baseURL = URL(string: "https://hn.algolia.com/api/v1")!
    private let firebaseBaseURL = URL(string: "https://hacker-news.firebaseio.com/v0")!
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// Fetches the entire nested comment tree (up to `maxComments`, default 10,000) in one Algolia request,
    /// aligns top-level & nested branch ordering with official Firebase HN `kids` ranking order across depths,
    /// backfills brand-new top-level Firebase comments Algolia hasn't indexed yet, and flattens in DFS order.
    public func fetchCommentTree(
        storyID: Int,
        maxComments: Int = 10_000,
        allowsExpensiveNetworkAccess: Bool = true,
        allowsConstrainedNetworkAccess: Bool = true
    ) async throws -> [Comment] {
        try Task.checkCancellation()
        async let algoliaResult = fetchAlgoliaTreeResult(
            storyID: storyID,
            allowsExpensive: allowsExpensiveNetworkAccess,
            allowsConstrained: allowsConstrainedNetworkAccess
        )
        async let rootKidsOrder = fetchFirebaseKidsOrder(
            itemID: storyID,
            allowsExpensive: allowsExpensiveNetworkAccess,
            allowsConstrained: allowsConstrainedNetworkAccess
        )

        let resolvedAlgolia = await algoliaResult
        let (initialRoot, algoliaError) = unpackAlgoliaResult(resolvedAlgolia, storyID: storyID)
        try Task.checkCancellation()
        var root = initialRoot
        var kidsByParentID: [Int: [Int]] = [:]
        if let rootKids = await rootKidsOrder, !rootKids.isEmpty {
            kidsByParentID[storyID] = rootKids
            root = await backfillMissingTopLevelComments(
                root: root,
                rootKids: rootKids,
                allowsExpensive: allowsExpensiveNetworkAccess,
                allowsConstrained: allowsConstrainedNetworkAccess
            )
        } else if let algoliaError {
            throw algoliaError
        }

        let branchParentIDs = Self.collectRankedBranchParentIDs(root: root, rootKidsOrder: kidsByParentID[storyID], limit: 40)
        if !branchParentIDs.isEmpty {
            let branchOrders = await fetchFirebaseKidsOrdersBatch(
                itemIDs: branchParentIDs,
                allowsExpensive: allowsExpensiveNetworkAccess,
                allowsConstrained: allowsConstrainedNetworkAccess
            )
            for (parentID, kids) in branchOrders { kidsByParentID[parentID] = kids }
        }
        return Self.flattenCommentTree(root: root, storyID: storyID, kidsOrderByParentID: kidsByParentID, maxComments: maxComments)
    }

    private func fetchAlgoliaTreeResult(
        storyID: Int,
        allowsExpensive: Bool,
        allowsConstrained: Bool
    ) async -> Result<AlgoliaItemDTO, Error> {
        do {
            return .success(try await fetchAlgoliaItemTree(storyID: storyID, allowsExpensive: allowsExpensive, allowsConstrained: allowsConstrained))
        } catch {
            return .failure(error)
        }
    }

    private func unpackAlgoliaResult(_ result: Result<AlgoliaItemDTO, Error>, storyID: Int) -> (AlgoliaItemDTO, Error?) {
        switch result {
        case let .success(fetched): return (fetched, nil)
        case let .failure(error):
            return (AlgoliaItemDTO(id: storyID, parentID: nil, author: nil, text: nil, createdAtEpoch: nil, children: []), error)
        }
    }

    private func backfillMissingTopLevelComments(
        root: AlgoliaItemDTO,
        rootKids: [Int],
        allowsExpensive: Bool,
        allowsConstrained: Bool
    ) async -> AlgoliaItemDTO {
        let existingRootIDs = Set((root.children ?? []).map(\.id))
        let missingTopIDs = rootKids.prefix(30).filter { !existingRootIDs.contains($0) }
        guard !missingTopIDs.isEmpty else { return root }
        let backfilled = await fetchFirebaseCommentsBatch(
            itemIDs: Array(missingTopIDs),
            allowsExpensive: allowsExpensive,
            allowsConstrained: allowsConstrained
        )
        guard !backfilled.isEmpty else { return root }
        return AlgoliaItemDTO(
            id: root.id,
            parentID: root.parentID,
            author: root.author,
            text: root.text,
            createdAtEpoch: root.createdAtEpoch,
            children: (root.children ?? []) + backfilled
        )
    }

    /// Walks the comment tree in BFS order (prioritizing Firebase top-ranked roots first)
    /// to select multi-child parent comments across all depths that need Firebase `kids` ordering.
    static func collectRankedBranchParentIDs(
        root: AlgoliaItemDTO,
        rootKidsOrder: [Int]?,
        limit: Int
    ) -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(min(limit, 150))
        var queue = orderedChildren(root.children ?? [], firebaseKidsOrder: rootKidsOrder)
        var head = 0
        while head < queue.count && result.count < limit {
            let node = queue[head]
            head += 1
            let kids = node.children ?? []
            if kids.count >= 2 {
                result.append(node.id)
            }
            if !kids.isEmpty {
                queue.append(contentsOf: kids)
            }
        }
        return result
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
        let clampedLimit = max(0, maxComments)
        guard clampedLimit > 0 else { return [] }
        var flattened: [Comment] = []
        flattened.reserveCapacity(min(clampedLimit, 500))
        var visitedIDs = Set<Int>()

        func visit(_ node: AlgoliaItemDTO, depth: Int) {
            guard flattened.count < clampedLimit, visitedIDs.insert(node.id).inserted else { return }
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
        since: Date? = nil,
        page: Int = 0,
        hitsPerPage: Int = 30
    ) async throws -> [Story] {
        let path = byDate ? "search_by_date" : "search"
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "tags", value: "story"),
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "hitsPerPage", value: String(hitsPerPage))
        ]
        if let since {
            items.append(URLQueryItem(name: "numericFilters", value: "created_at_i>\(Int(since.timeIntervalSince1970))"))
        }
        components.queryItems = items
        let (data, response) = try await session.data(from: components.url!)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        let responseDTO = try JSONDecoder().decode(AlgoliaSearchResponseDTO.self, from: data)
        return responseDTO.hits.compactMap { hit in
            guard let id = Int(hit.objectID), let title = hit.title else { return nil }
            let sanitizedURL = hit.url.flatMap(URL.init(string:)).map(URLSanitizer.sanitize)
            return Story(
                id: id, title: title, url: sanitizedURL, textHTML: hit.storyText,
                author: hit.author ?? "[unknown]", score: hit.points ?? 0,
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
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.allowsExpensiveNetworkAccess = allowsExpensive
        request.allowsConstrainedNetworkAccess = allowsConstrained
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(AlgoliaItemDTO.self, from: data)
    }

    func fetchFirebaseKidsOrder(
        itemID: Int,
        allowsExpensive: Bool,
        allowsConstrained: Bool
    ) async -> [Int]? {
        let url = firebaseBaseURL.appendingPathComponent("item/\(itemID).json")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.allowsExpensiveNetworkAccess = allowsExpensive
        request.allowsConstrainedNetworkAccess = allowsConstrained
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) ?? true,
              let item = try? JSONDecoder().decode(FirebaseCommentDTO.self, from: data) else {
            return nil
        }
        return item.kids
    }

    func fetchFirebaseComment(
        itemID: Int,
        allowsExpensive: Bool,
        allowsConstrained: Bool
    ) async -> AlgoliaItemDTO? {
        let url = firebaseBaseURL.appendingPathComponent("item/\(itemID).json")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.allowsExpensiveNetworkAccess = allowsExpensive
        request.allowsConstrainedNetworkAccess = allowsConstrained
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) ?? true,
              let item = try? JSONDecoder().decode(FirebaseCommentDTO.self, from: data),
              item.deleted != true, item.dead != true,
              let text = item.text, !text.isEmpty else {
            return nil
        }
        return AlgoliaItemDTO(
            id: item.id,
            parentID: item.parent,
            author: item.author,
            text: text,
            createdAtEpoch: item.time,
            children: []
        )
    }

    func fetchFirebaseCommentsBatch(
        itemIDs: [Int],
        allowsExpensive: Bool,
        allowsConstrained: Bool
    ) async -> [AlgoliaItemDTO] {
        var results: [AlgoliaItemDTO] = []
        await withTaskGroup(of: AlgoliaItemDTO?.self) { group in
            for itemID in itemIDs {
                group.addTask {
                    await self.fetchFirebaseComment(
                        itemID: itemID,
                        allowsExpensive: allowsExpensive,
                        allowsConstrained: allowsConstrained
                    )
                }
            }
            for await item in group {
                if let item { results.append(item) }
            }
        }
        return results
    }

    func fetchFirebaseKidsOrdersBatch(
        itemIDs: [Int],
        allowsExpensive: Bool,
        allowsConstrained: Bool
    ) async -> [Int: [Int]] {
        var orders: [Int: [Int]] = [:]
        await withTaskGroup(of: (Int, [Int]?).self) { group in
            var iterator = itemIDs.makeIterator()
            for _ in 0..<16 {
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

private struct FirebaseCommentDTO: Decodable {
    let id: Int; let parent: Int?; let author: String?; let text: String?; let time: Int?; let kids: [Int]?; let deleted: Bool?; let dead: Bool?
    enum CodingKeys: String, CodingKey { case id, parent, text, time, kids, deleted, dead; case author = "by" }
}

struct AlgoliaItemDTO: Decodable, Sendable {
    let id: Int; let parentID: Int?; let author: String?; let text: String?; let createdAtEpoch: Int?; let children: [AlgoliaItemDTO]?
    enum CodingKeys: String, CodingKey { case id, author, text, children; case parentID = "parent_id"; case createdAtEpoch = "created_at_i" }
}

private struct AlgoliaSearchResponseDTO: Decodable { let hits: [AlgoliaHitDTO] }

private struct AlgoliaHitDTO: Decodable {
    let objectID: String; let title: String?; let url: String?; let storyText: String?; let author: String?
    let points: Int?; let numComments: Int?; let createdAtEpoch: Int?
    enum CodingKeys: String, CodingKey {
        case objectID, title, url, author, points
        case storyText = "story_text"; case numComments = "num_comments"; case createdAtEpoch = "created_at_i"
    }
}
