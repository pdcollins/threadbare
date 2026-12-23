import ActivityKit
import HNCore
import SwiftUI
import WidgetKit

struct FlightPackLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FlightPackActivityAttributes.self) { context in
            LockScreenFlightPackView(state: context.state)
                .activityBackgroundTint(Color(.systemBackground).opacity(0.88))
                .activitySystemActionForegroundColor(phaseTint(for: context.state.phase))
        } dynamicIsland: { context in
            let state = context.state
            let iconName = phaseSymbol(for: state)
            let accentColor = phaseTint(for: state.phase)
            let fraction = progressFraction(for: state)

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("THREADBARE")
                            .font(.system(size: 9, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(.secondary)
                        Label(phaseShortTitle(for: state.phase), systemImage: iconName)
                            .font(.caption.bold())
                            .foregroundStyle(accentColor)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if state.phase == .complete {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.green)
                    } else {
                        Text("\(state.completedStories)/\(state.totalStories)")
                            .font(.caption.bold().monospacedDigit())
                            .foregroundStyle(accentColor)
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        TwoPhaseProgressTrack(state: state)
                        Text(state.currentTitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            } compactLeading: {
                Image(systemName: iconName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accentColor)
                    .frame(width: 20, height: 20)
                    .geometryGroup()
                    .contentTransition(.identity)
                    .animation(nil, value: state.phase)
                    .animation(nil, value: state.completedStories)
            } compactTrailing: {
                ZStack {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.green)
                        .opacity(state.phase == .complete ? 1 : 0)
                    DynamicIslandProgressRing(progress: fraction, tint: accentColor)
                        .opacity(state.phase == .complete ? 0 : 1)
                }
                .frame(width: 20, height: 20)
                .geometryGroup()
                .contentTransition(.identity)
                .animation(nil, value: state.phase)
                .animation(nil, value: state.completedStories)
            } minimal: {
                ZStack {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.green)
                        .opacity(state.phase == .complete ? 1 : 0)
                    DynamicIslandProgressRing(progress: fraction, symbolName: iconName, tint: accentColor)
                        .opacity(state.phase == .complete ? 0 : 1)
                }
                .frame(width: 20, height: 20)
                .geometryGroup()
                .contentTransition(.identity)
                .animation(nil, value: state.phase)
                .animation(nil, value: state.completedStories)
            }
        }
    }
}

private struct LockScreenFlightPackView: View {
    let state: FlightPackActivityAttributes.ContentState

    private var tint: Color { phaseTint(for: state.phase) }
    private var iconName: String { phaseSymbol(for: state) }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            headerRow
            TwoPhaseProgressTrack(state: state)
            footerRow
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private var headerRow: some View {
        HStack(spacing: 11) {
            Image(systemName: iconName)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text("THREADBARE READER")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
                Text(phaseHeadline(for: state.phase))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            statusBadge
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        if state.phase == .complete {
            Label("Done", systemImage: "checkmark.circle.fill")
                .font(.caption.weight(.bold))
                .foregroundStyle(.green)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.green.opacity(0.15), in: Capsule())
        } else {
            Text("\(state.completedStories) / \(state.totalStories)")
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(tint)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(tint.opacity(0.15), in: Capsule())
                .lineLimit(1)
        }
    }

    private var footerRow: some View {
        HStack(spacing: 6) {
            Text(footerPrefix)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tint)
            Text(state.currentTitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
    }

    private var footerPrefix: String {
        switch state.phase {
        case .downloading: "Saving"
        case .processing: "Formatting"
        case .complete: "Ready"
        }
    }
}

/// Visual two-stage progress bar showing Phase 1 (Download, orange) → Phase 2 (Process, blue) → Ready (green).
private struct TwoPhaseProgressTrack: View {
    let state: FlightPackActivityAttributes.ContentState

    private var stageProgress: Double { progressFraction(for: state) }

    private var downloadFill: Double {
        switch state.phase {
        case .downloading: max(0.06, stageProgress)
        case .processing, .complete: 1.0
        }
    }

    private var processFill: Double {
        switch state.phase {
        case .downloading: 0.0
        case .processing: max(0.06, stageProgress)
        case .complete: 1.0
        }
    }

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 5) {
                segmentBar(fill: downloadFill, color: state.phase == .complete ? .green : .orange)
                segmentBar(fill: processFill, color: state.phase == .complete ? .green : .blue)
            }
            .frame(height: 6)

            HStack {
                stepLabel("Download", isActive: state.phase == .downloading, isDone: state.phase != .downloading, activeColor: .orange)
                Spacer()
                stepLabel("Process", isActive: state.phase == .processing, isDone: state.phase == .complete, activeColor: .blue)
                Spacer()
                stepLabel("Ready", isActive: state.phase == .complete, isDone: false, activeColor: .green)
            }
        }
    }

    private func segmentBar(fill: Double, color: Color) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                if fill > 0 {
                    Capsule()
                        .fill(color)
                        .frame(width: max(6, proxy.size.width * min(1, fill)))
                }
            }
        }
    }

    private func stepLabel(_ title: String, isActive: Bool, isDone: Bool, activeColor: Color) -> some View {
        HStack(spacing: 3) {
            if isDone {
                Image(systemName: "checkmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            Text(title)
                .font(.system(size: 10, weight: isActive ? .bold : .medium))
                .foregroundStyle(isActive ? activeColor : .secondary)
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
                .inset(by: 1.25)
                .stroke(tint.opacity(0.28), lineWidth: 2.2)
            ArcProgressShape(progress: min(1, max(0.06, progress)), lineWidth: 2.2)
                .stroke(tint, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
            if let symbolName {
                Image(systemName: symbolName)
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(tint)
            }
        }
        .frame(width: 18, height: 18)
        .geometryGroup()
    }
}

/// Draws a progress arc directly from -90° with no `.trim()` or `.rotationEffect()` affine transform,
/// preventing SpringBoard's Dynamic Island compositor from spring-bouncing the icon on activity updates.
private struct ArcProgressShape: Shape {
    let progress: Double
    let lineWidth: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = max(1, min(rect.width, rect.height) / 2 - lineWidth / 2)
        let startAngle = Angle.degrees(-90)
        let endAngle = Angle.degrees(-90 + 360 * progress)
        path.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
        return path
    }
}

private func phaseTint(for phase: FlightPackActivityPhase) -> Color {
    switch phase {
    case .downloading: .orange
    case .processing: .blue
    case .complete: .green
    }
}

private func phaseSymbol(for state: FlightPackActivityAttributes.ContentState) -> String {
    switch state.phase {
    case .downloading: "arrow.down"
    case .processing: state.usesIntelligence ? "sparkles" : "doc.plaintext"
    case .complete: "checkmark"
    }
}

private func phaseHeadline(for phase: FlightPackActivityPhase) -> String {
    switch phase {
    case .downloading: "Downloading Articles"
    case .processing: "Processing Offline"
    case .complete: "Ready for Offline Reading"
    }
}

private func phaseShortTitle(for phase: FlightPackActivityPhase) -> String {
    switch phase {
    case .downloading: "Downloading"
    case .processing: "Processing"
    case .complete: "Ready Offline"
    }
}

private func progressFraction(for state: FlightPackActivityAttributes.ContentState) -> Double {
    state.phase == .complete ? 1.0 : Double(state.completedStories) / Double(max(1, state.totalStories))
}
