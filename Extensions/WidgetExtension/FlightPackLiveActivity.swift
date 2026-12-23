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
            let accentColor: Color = isProcessing ? .blue : .orange

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(headerTitle, systemImage: iconName)
                        .font(.subheadline.bold())
                        .foregroundStyle(accentColor)
                    Spacer()
                    Text("\(context.state.completedStories)/\(context.state.totalStories)")
                        .font(.caption.monospacedDigit())
                        .lineLimit(1)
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
            let iconName = isProcessing ? "sparkles" : "arrow.down"
            let accentColor: Color = isProcessing ? .blue : .orange
            let fraction = Double(context.state.completedStories) / Double(max(1, context.state.totalStories))

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(isProcessing ? "Processing" : "Downloading", systemImage: iconName)
                        .font(.caption.bold())
                        .foregroundStyle(accentColor)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(context.state.completedStories)/\(context.state.totalStories)")
                        .font(.caption.monospacedDigit())
                        .lineLimit(1)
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
                Image(systemName: iconName)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(accentColor)
            } compactTrailing: {
                DynamicIslandProgressRing(progress: fraction, tint: accentColor)
            } minimal: {
                DynamicIslandProgressRing(progress: fraction, symbolName: iconName, tint: accentColor)
            }
        }
    }
}

private struct DynamicIslandProgressRing: View {
    let progress: Double
    var symbolName: String?
    let tint: Color

    var body: some View {
        ZStack {
            Circle()
                .stroke(tint.opacity(0.28), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: min(1, max(0.05, progress)))
                .stroke(tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if let symbolName {
                Image(systemName: symbolName)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(tint)
            }
        }
        .frame(width: 20, height: 20)
    }
}
