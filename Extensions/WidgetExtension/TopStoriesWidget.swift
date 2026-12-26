import HNCore
import OfflineStorage
import SwiftUI
import WidgetKit

struct WidgetStoryItem: Identifiable, Sendable {
    let id: Int
    let title: String

    var deepLinkURL: URL {
        URL(string: "threadbare://story/\(id)")!
    }
}

struct TopStoriesEntry: TimelineEntry {
    let date: Date
    let items: [WidgetStoryItem]
}

struct TopStoriesProvider: TimelineProvider {
    func placeholder(in context: Context) -> TopStoriesEntry {
        TopStoriesEntry(
            date: .now,
            items: [WidgetStoryItem(id: 0, title: "Offline Hacker News Ready for Reading")]
        )
    }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (TopStoriesEntry) -> Void) {
        if context.isPreview {
            completion(placeholder(in: context))
            return
        }
        Task {
            let items = await Self.loadOfflineStories()
            completion(TopStoriesEntry(
                date: .now,
                items: items.isEmpty ? [WidgetStoryItem(id: 0, title: "Open Threadbare to download top posts")] : items
            ))
        }
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<TopStoriesEntry>) -> Void) {
        Task {
            let items = await Self.loadOfflineStories()
            let entry = TopStoriesEntry(
                date: .now,
                items: items.isEmpty
                    ? [WidgetStoryItem(id: 0, title: "Open Threadbare to download top posts")]
                    : items
            )
            let nextUpdate = Calendar.current.date(byAdding: .hour, value: 1, to: .now) ?? .now
            completion(Timeline(entries: [entry], policy: .after(nextUpdate)))
        }
    }

    private static func loadOfflineStories() async -> [WidgetStoryItem] {
        let mainBundleID = Bundle.main.bundleIdentifier?.replacingOccurrences(of: ".WidgetExtension", with: "") ?? "com.example.threadbare"
        guard let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.\(mainBundleID)") else {
            return []
        }
        let dbURL = groupURL.appendingPathComponent("threadbare.sqlite")
        guard FileManager.default.fileExists(atPath: dbURL.path),
              let database = try? DatabaseManager(databaseURL: dbURL, readOnly: true) else {
            return []
        }
        let repo = StoryRepository(database: database)
        let stories = (try? await repo.fetchStories(feed: .top, onlyOfflineReady: true, limit: 5)) ?? []
        return stories.map { WidgetStoryItem(id: $0.id, title: $0.title) }
    }
}

struct TopStoriesWidgetView: View {
    let entry: TopStoriesEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Threadbare", systemImage: "newspaper.fill")
                .font(.caption.bold())
                .foregroundStyle(.orange)
            ForEach(entry.items.prefix(3)) { item in
                if item.id > 0 {
                    Link(destination: item.deepLinkURL) {
                        Text(item.title)
                            .font(.caption)
                            .lineLimit(2)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    Text(item.title)
                        .font(.caption)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

struct TopStoriesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TopStoriesWidget", provider: TopStoriesProvider()) { entry in
            TopStoriesWidgetView(entry: entry)
        }
        .configurationDisplayName("Threadbare Top Posts")
        .description("Glance at your saved offline Hacker News headlines.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}

@main
struct ThreadbareWidgets: WidgetBundle {
    var body: some Widget {
        TopStoriesWidget()
        FlightPackLiveActivityWidget()
    }
}

#Preview("Small Widget", as: .systemSmall) {
    TopStoriesWidget()
} timeline: {
    TopStoriesEntry(
        date: .now,
        items: [
            WidgetStoryItem(id: 900_101, title: "Designing Offline-First SQLite Architecture on iOS"),
            WidgetStoryItem(id: 900_102, title: "Field Notes on Deterministic PDF Rendering"),
            WidgetStoryItem(id: 900_103, title: "Ask HN: Best practices for offline reading caches?")
        ]
    )
}

#Preview("Medium Widget", as: .systemMedium) {
    TopStoriesWidget()
} timeline: {
    TopStoriesEntry(
        date: .now,
        items: [
            WidgetStoryItem(id: 900_101, title: "Designing Offline-First SQLite Architecture on iOS"),
            WidgetStoryItem(id: 900_102, title: "Field Notes on Deterministic PDF Rendering"),
            WidgetStoryItem(id: 900_103, title: "Ask HN: Best practices for offline reading caches?")
        ]
    )
}

#Preview("Accessory Rectangular", as: .accessoryRectangular) {
    TopStoriesWidget()
} timeline: {
    TopStoriesEntry(
        date: .now,
        items: [
            WidgetStoryItem(id: 900_101, title: "Designing Offline-First SQLite Architecture on iOS"),
            WidgetStoryItem(id: 900_102, title: "Field Notes on Deterministic PDF Rendering")
        ]
    )
}
