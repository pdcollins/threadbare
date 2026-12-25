import CoreSpotlight
import Foundation
import HNCore
import UniformTypeIdentifiers

/// Indexes archived offline articles into iOS Spotlight so users can search
/// their offline HN library straight from the Home Screen.
public enum SpotlightIndexer {
    public static func index(story: Story, archive: ArchivedArticle) async throws {
        try await indexBatch([(story: story, archive: archive)])
    }

    public static func indexBatch(_ entries: [(story: Story, archive: ArchivedArticle)]) async throws {
        guard !entries.isEmpty else { return }
        let items = entries.map { entry -> CSSearchableItem in
            let attributes = CSSearchableItemAttributeSet(contentType: .text)
            attributes.title = entry.story.title
            attributes.contentDescription = entry.archive.excerpt ?? String(entry.archive.plainText.prefix(240))
            attributes.keywords = [entry.story.domain, entry.story.author, "Hacker News"].compactMap { $0 }
            return CSSearchableItem(
                uniqueIdentifier: "hn-story-\(entry.story.id)",
                domainIdentifier: "offline-articles",
                attributeSet: attributes
            )
        }
        try await CSSearchableIndex.default().indexSearchableItems(items)
    }

    public static func remove(storyIDs: [Int]) async {
        guard !storyIDs.isEmpty else { return }
        let identifiers = storyIDs.map { "hn-story-\($0)" }
        try? await CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: identifiers)
    }

    public static func removeAll() async {
        try? await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: ["offline-articles"])
    }
}
