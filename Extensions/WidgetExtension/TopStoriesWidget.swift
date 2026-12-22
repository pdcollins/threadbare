import HNCore
import OfflineStorage
import SwiftUI
import WidgetKit

struct WidgetStoryItem: Identifiable, Sendable {
    let id: Int
    let title: String

    var deepLinkURL: URL {
        URL(string: "offlinehn://story/\(id)")!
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

    func getSnapshot(in context: Context, completion: @escaping (TopStoriesEntry) -> Void) {
        completion(placeholder(in: context))
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<TopStoriesEntry>) -> Void) {
        Task {
            var items: [WidgetStoryItem] = []
            let mainBundleID = Bundle.main.bundleIdentifier?.replacingOccurrences(of: ".WidgetExtension", with: "") ?? "com.example.offlinehn"
            if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.\(mainBundleID)"),
               let database = try? DatabaseManager(databaseURL: groupURL.appendingPathComponent("offlinehn.sqlite")) {
                let repo = StoryRepository(database: database)
                let stories = (try? await repo.fetchStories(feed: .top, onlyOfflineReady: true, limit: 5)) ?? []
                items = stories.map { WidgetStoryItem(id: $0.id, title: $0.title) }
            }
            let entry = TopStoriesEntry(
                date: .now,
                items: items.isEmpty
                    ? [WidgetStoryItem(id: 0, title: "Open OfflineHN to download top stories")]
                    : items
            )
            let nextUpdate = Calendar.current.date(byAdding: .hour, value: 1, to: .now) ?? .now
            completion(Timeline(entries: [entry], policy: .after(nextUpdate)))
        }
    }
}

struct TopStoriesWidgetView: View {
    let entry: TopStoriesEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Offline HN", systemImage: "newspaper.fill")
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
        .configurationDisplayName("Offline HN Top Stories")
        .description("Glance at your cached offline Hacker News headlines.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}

@main
struct OfflineHNWidgets: WidgetBundle {
    var body: some Widget {
        TopStoriesWidget()
        FlightPackLiveActivityWidget()
    }
}
