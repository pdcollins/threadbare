import ActivityKit
import HNCore
import SwiftUI
import WidgetKit

struct FlightPackLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FlightPackActivityAttributes.self) { context in
            // Lock Screen / Notification Center Banner
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Downloading HN Flight Pack", systemImage: "airplane.circle.fill")
                        .font(.subheadline.bold())
                        .foregroundStyle(.orange)
                    Spacer()
                    Text("\(context.state.completedStories)/\(context.state.totalStories)")
                        .font(.caption.monospacedDigit())
                }
                ProgressView(
                    value: Double(context.state.completedStories),
                    total: Double(max(1, context.state.totalStories))
                )
                .tint(.orange)
                Text(context.state.currentTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("Flight Pack", systemImage: "airplane.circle.fill")
                        .font(.caption.bold())
                        .foregroundStyle(.orange)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(context.state.completedStories)/\(context.state.totalStories)")
                        .font(.caption.monospacedDigit())
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(
                            value: Double(context.state.completedStories),
                            total: Double(max(1, context.state.totalStories))
                        )
                        .tint(.orange)
                        Text(context.state.currentTitle)
                            .font(.caption2)
                            .lineLimit(1)
                    }
                }
            } compactLeading: {
                Image(systemName: "airplane.circle.fill").foregroundStyle(.orange)
            } compactTrailing: {
                Text("\(context.state.completedStories)/\(context.state.totalStories)")
                    .font(.caption2.monospacedDigit())
            } minimal: {
                Image(systemName: "airplane.circle.fill").foregroundStyle(.orange)
            }
        }
    }
}
