import SwiftUI
import WidgetKit

struct TopStoriesEntry: TimelineEntry {
    let date: Date
    let headlines: [String]
}

struct TopStoriesProvider: TimelineProvider {
    func placeholder(in context: Context) -> TopStoriesEntry {
        TopStoriesEntry(date: .now, headlines: ["Show HN: Offline Reader for iPhone Duo"])
    }

    func getSnapshot(in context: Context, completion: @escaping (TopStoriesEntry) -> Void) {
        completion(placeholder(in: context))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TopStoriesEntry>) -> Void) {
        let entry = placeholder(in: context)
        let nextUpdate = Calendar.current.date(byAdding: .hour, value: 1, to: .now) ?? .now
        completion(Timeline(entries: [entry], policy: .after(nextUpdate)))
    }
}

struct TopStoriesWidgetView: View {
    let entry: TopStoriesEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Offline HN", systemImage: "newspaper.fill")
                .font(.caption.bold())
                .foregroundStyle(.orange)
            ForEach(entry.headlines.prefix(3), id: \.self) { headline in
                Text(headline)
                    .font(.caption)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

@main
struct OfflineHNWidgets: WidgetBundle {
    var body: some Widget {
        StaticConfiguration(kind: "TopStoriesWidget", provider: TopStoriesProvider()) { entry in
            TopStoriesWidgetView(entry: entry)
        }
        .configurationDisplayName("Offline HN Top Stories")
        .description("Glance at your cached offline Hacker News headlines.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}
