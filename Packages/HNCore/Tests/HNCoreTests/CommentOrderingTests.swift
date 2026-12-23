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
