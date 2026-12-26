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
                    } else if state.phase == .awaitingProcessing {
                        Text("Open")
                            .font(.caption.bold())
                            .foregroundStyle(.blue)
                            .lineLimit(1)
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
                    .foregroundStyle(accentColor)
            } compactTrailing: {
                if state.phase == .complete {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else if state.phase == .awaitingProcessing {
                    Image(systemName: "arrow.up.forward.app.fill")
                        .foregroundStyle(.blue)
                } else {
                    Text("\(Int((fraction * 100).rounded()))%")
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                        .foregroundStyle(accentColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                }
            } minimal: {
                Image(systemName: state.phase == .complete ? "checkmark.circle.fill" : iconName)
                    .foregroundStyle(accentColor)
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
                Text("THREADBARE")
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
        } else if state.phase == .awaitingProcessing {
            Label("Open App", systemImage: "arrow.up.forward.app")
                .font(.caption.weight(.bold))
                .foregroundStyle(.blue)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.blue.opacity(0.15), in: Capsule())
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
        case .awaitingProcessing: "Queued"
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
        case .processing, .awaitingProcessing, .complete: 1.0
        }
    }

    private var processFill: Double {
        switch state.phase {
        case .downloading, .awaitingProcessing: 0.0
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
                stepLabel("Format", isActive: state.phase == .processing || state.phase == .awaitingProcessing, isDone: state.phase == .complete, activeColor: .blue)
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

private func phaseTint(for phase: FlightPackActivityPhase) -> Color {
    switch phase {
    case .downloading: .orange
    case .processing, .awaitingProcessing: .blue
    case .complete: .green
    }
}

private func phaseSymbol(for state: FlightPackActivityAttributes.ContentState) -> String {
    switch state.phase {
    case .downloading: "arrow.down"
    case .processing, .awaitingProcessing: state.usesIntelligence ? "sparkles" : "doc.plaintext"
    case .complete: "checkmark"
    }
}

private func phaseHeadline(for phase: FlightPackActivityPhase) -> String {
    switch phase {
    case .downloading: "Downloading Posts"
    case .processing: "Formatting Offline"
    case .awaitingProcessing: "Downloaded · Open to Format"
    case .complete: "Ready for Offline Reading"
    }
}

private func phaseShortTitle(for phase: FlightPackActivityPhase) -> String {
    switch phase {
    case .downloading: "Downloading"
    case .processing: "Formatting"
    case .awaitingProcessing: "Open to Format"
    case .complete: "Ready Offline"
    }
}

private func progressFraction(for state: FlightPackActivityPhase, completed: Int, total: Int) -> Double {
    switch state {
    case .complete, .awaitingProcessing: 1.0
    case .downloading, .processing: Double(completed) / Double(max(1, total))
    }
}

private func progressFraction(for state: FlightPackActivityAttributes.ContentState) -> Double {
    progressFraction(for: state.phase, completed: state.completedStories, total: state.totalStories)
}

#Preview("Flight Pack — Lock Screen", as: .content, using: FlightPackActivityAttributes()) {
    FlightPackLiveActivityWidget()
} contentStates: {
    FlightPackActivityAttributes.ContentState(
        phase: .downloading,
        completedStories: 4,
        totalStories: 20,
        currentTitle: "Designing Offline-First SQLite Architecture on iOS",
        usesIntelligence: true
    )
    FlightPackActivityAttributes.ContentState(
        phase: .processing,
        completedStories: 14,
        totalStories: 20,
        currentTitle: "Field Notes on Deterministic PDF Rendering",
        usesIntelligence: true
    )
    FlightPackActivityAttributes.ContentState(
        phase: .awaitingProcessing,
        completedStories: 20,
        totalStories: 20,
        currentTitle: "Open Threadbare to finish formatting offline",
        usesIntelligence: false
    )
    FlightPackActivityAttributes.ContentState(
        phase: .complete,
        completedStories: 20,
        totalStories: 20,
        currentTitle: "20 posts saved for offline reading",
        usesIntelligence: true
    )
}

#Preview("Flight Pack — Dynamic Island Expanded", as: .dynamicIsland(.expanded), using: FlightPackActivityAttributes()) {
    FlightPackLiveActivityWidget()
} contentStates: {
    FlightPackActivityAttributes.ContentState(
        phase: .downloading,
        completedStories: 4,
        totalStories: 20,
        currentTitle: "Designing Offline-First SQLite Architecture on iOS",
        usesIntelligence: true
    )
    FlightPackActivityAttributes.ContentState(
        phase: .complete,
        completedStories: 20,
        totalStories: 20,
        currentTitle: "20 posts saved for offline reading",
        usesIntelligence: true
    )
}

#Preview("Flight Pack — Dynamic Island Compact", as: .dynamicIsland(.compact), using: FlightPackActivityAttributes()) {
    FlightPackLiveActivityWidget()
} contentStates: {
    FlightPackActivityAttributes.ContentState(
        phase: .processing,
        completedStories: 12,
        totalStories: 20,
        currentTitle: "Formatting offline posts",
        usesIntelligence: true
    )
}
