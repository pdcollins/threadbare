import ActivityKit
import HNCore
import SwiftUI
import WidgetKit

struct FlightPackLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FlightPackActivityAttributes.self) { context in
            let isProcessing = context.state.currentTitle.hasPrefix("Processing")
            let iconName = isProcessing ? "sparkles" : "arrow.down.circle.fill"
            let headerTitle = isProcessing ? "Processing Offline" : "Downloading Articles"
            let accentColor: Color = isProcessing ? .green : .orange

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(headerTitle, systemImage: iconName)
                        .font(.subheadline.bold())
                        .foregroundStyle(accentColor)
                    Spacer()
                    Text("\(context.state.completedStories)/\(context.state.totalStories)")
                        .font(.caption.monospacedDigit())
                }
                ProgressView(
                    value: Double(context.state.completedStories),
                    total: Double(max(1, context.state.totalStories))
                )
                .tint(accentColor)
                Text(context.state.currentTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding()
        } dynamicIsland: { context in
            let isProcessing = context.state.currentTitle.hasPrefix("Processing")
            let iconName = isProcessing ? "sparkles" : "arrow.down.circle.fill"
            let accentColor: Color = isProcessing ? .green : .orange

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(isProcessing ? "Processing" : "Downloading", systemImage: iconName)
                        .font(.caption.bold())
                        .foregroundStyle(accentColor)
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
                        .tint(accentColor)
                        Text(context.state.currentTitle)
                            .font(.caption2)
                            .lineLimit(1)
                    }
                }
            } compactLeading: {
                Image(systemName: iconName).foregroundStyle(accentColor)
            } compactTrailing: {
                Text("\(context.state.completedStories)/\(context.state.totalStories)")
                    .font(.caption2.monospacedDigit())
            } minimal: {
                Image(systemName: iconName).foregroundStyle(accentColor)
            }
        }
    }
}
