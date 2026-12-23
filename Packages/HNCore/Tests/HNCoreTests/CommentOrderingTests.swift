import Foundation
@testable import HNCore
import Testing

@Test func commentTreeReordersChildrenToMatchFirebaseHNWebsiteRanking() {
    let replyA = AlgoliaItemDTO(id: 201, parentID: 102, author: "alice", text: "First chronologically", createdAtEpoch: 10, children: [])
    let replyB = AlgoliaItemDTO(id: 202, parentID: 102, author: "bob", text: "Top-ranked reply", createdAtEpoch: 20, children: [])
    let rootOldest = AlgoliaItemDTO(id: 101, parentID: 500, author: "first", text: "Oldest comment", createdAtEpoch: 1, children: [])
    let rootTopRanked = AlgoliaItemDTO(
        id: 102,
        parentID: 500,
        author: "top",
        text: "Top ranked on HN",
        createdAtEpoch: 5,
        children: [replyA, replyB]
    )
    let root = AlgoliaItemDTO(
        id: 500,
        parentID: nil,
        author: "op",
        text: nil,
        createdAtEpoch: 0,
        children: [rootOldest, rootTopRanked]
    )

    let comments = AlgoliaHNClient.flattenCommentTree(
        root: root,
        storyID: 500,
        kidsOrderByParentID: [
            500: [102, 101],
            102: [202, 201]
        ],
        maxComments: 10_000
    )

    #expect(comments.map(\.id) == [102, 202, 201, 101])
    #expect(comments.map(\.depth) == [0, 1, 1, 0])
}

@Test func rankedBranchParentSelectionPrioritizesTopRankedThreadsAndDeepReplies() {
    let deepA = AlgoliaItemDTO(id: 301, parentID: 201, author: "a", text: "a", createdAtEpoch: 1, children: [])
    let deepB = AlgoliaItemDTO(id: 302, parentID: 201, author: "b", text: "b", createdAtEpoch: 2, children: [])
    let midA = AlgoliaItemDTO(id: 201, parentID: 102, author: "m1", text: "m1", createdAtEpoch: 3, children: [deepA, deepB])
    let midB = AlgoliaItemDTO(id: 202, parentID: 102, author: "m2", text: "m2", createdAtEpoch: 4, children: [])
    let lowReply1 = AlgoliaItemDTO(id: 203, parentID: 101, author: "l1", text: "l1", createdAtEpoch: 5, children: [])
    let lowReply2 = AlgoliaItemDTO(id: 204, parentID: 101, author: "l2", text: "l2", createdAtEpoch: 6, children: [])
    let rootLow = AlgoliaItemDTO(id: 101, parentID: 500, author: "low", text: "low", createdAtEpoch: 1, children: [lowReply1, lowReply2])
    let rootHigh = AlgoliaItemDTO(id: 102, parentID: 500, author: "high", text: "high", createdAtEpoch: 2, children: [midA, midB])
    let root = AlgoliaItemDTO(id: 500, parentID: nil, author: "op", text: nil, createdAtEpoch: 0, children: [rootLow, rootHigh])

    let parentIDs = AlgoliaHNClient.collectRankedBranchParentIDs(
        root: root,
        rootKidsOrder: [102, 101],
        limit: 10
    )
    // Top-ranked root 102 comes before 101, and nested multi-child parent 201 is included too
    #expect(parentIDs == [102, 101, 201])
}
