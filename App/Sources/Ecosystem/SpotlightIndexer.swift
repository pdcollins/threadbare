import CoreSpotlight
import Foundation
import HNCore
import UniformTypeIdentifiers

/// Indexes archived offline articles into iOS Spotlight so users can search
/// their offline HN library straight from the Home Screen.
public enum SpotlightIndexer {
    public static func index(story: Story, archive: ArchivedArticle) async throws {
        let attributes = CSSearchableItemAttributeSet(contentType: .text)
        attributes.title = story.title
        attributes.contentDescription = archive.excerpt ?? String(archive.plainText.prefix(240))
        attributes.keywords = [story.domain, story.author, "Hacker News"].compactMap { $0 }

        let item = CSSearchableItem(
            uniqueIdentifier: "hn-story-\(story.id)",
            domainIdentifier: "offline-articles",
            attributeSet: attributes
        )
        try await CSSearchableIndex.default().indexSearchableItems([item])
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
