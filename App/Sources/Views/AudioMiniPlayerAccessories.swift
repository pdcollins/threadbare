import AudioReader
import SwiftUI

struct AudioPlaybackNoticePill: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "headphones.circle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .padding(4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notice")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.18), radius: 10, x: 0, y: 4)
        .frame(maxWidth: 520)
    }
}

struct AudioLiveTranscriptSection: View {
    let text: String
    let spokenRange: NSRange?

    private var highlightedText: AttributedString {
        var attributed = AttributedString(text)
        attributed.foregroundColor = .secondary
        if let spokenRange, spokenRange.length > 0,
           let swiftRange = Range(spokenRange, in: text),
           let lower = AttributedString.Index(swiftRange.lowerBound, within: attributed),
           let upper = AttributedString.Index(swiftRange.upperBound, within: attributed) {
            attributed[lower..<upper].foregroundColor = .orange
            attributed[lower..<upper].font = .subheadline.weight(.semibold)
            if lower > attributed.startIndex {
                attributed[attributed.startIndex..<lower].foregroundColor = .primary
            }
        } else {
            attributed.foregroundColor = .primary
        }
        return attributed
    }

    var body: some View {
        ScrollView {
            Text(highlightedText)
                .font(.subheadline)
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
        .frame(maxHeight: 112)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }
}

struct AudioSleepTimerButton: View {
    @Environment(AudioReaderController.self) private var audioReader

    private var isActive: Bool { audioReader.sleepTimerOption != .off }

    private func formattedTime(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", clamped / 60, clamped % 60)
    }

    var body: some View {
        Menu {
            ForEach(SleepTimerOption.menuChoices, id: \.self) { option in
                Button {
                    audioReader.setSleepTimer(option)
                } label: {
                    if audioReader.sleepTimerOption == option {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
            if isActive {
                Divider()
                Button(role: .destructive) {
                    audioReader.cancelSleepTimer()
                } label: {
                    Label("Turn Off Sleep Timer", systemImage: "xmark.circle")
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isActive ? "moon.zzz.fill" : "moon.zzz")
                    .font(.system(size: 14, weight: .semibold))
                if let remaining = audioReader.sleepTimerRemainingSeconds {
                    Text(formattedTime(remaining))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                } else if audioReader.sleepTimerOption == .endOfArticle {
                    Text("End")
                        .font(.caption2.weight(.semibold))
                }
            }
            .foregroundStyle(isActive ? .orange : .primary)
            .frame(minWidth: 36, minHeight: 36)
            .padding(.horizontal, isActive ? 8 : 0)
            .background(isActive ? Color.orange.opacity(0.16) : Color.primary.opacity(0.10), in: Capsule())
            .contentShape(Capsule())
        }
        .accessibilityLabel(isActive ? "Sleep timer active: \(audioReader.sleepTimerOption.label)" : "Sleep timer")
    }
}

struct AudioScrubbableTimeline: View {
    @Environment(AudioReaderController.self) private var audioReader
    @State private var scrubFraction: Double?

    private var liveProgressFraction: Double {
        let total = audioReader.totalDurationSeconds
        if total > 0 { return min(1, max(0, audioReader.elapsedDurationSeconds / total)) }
        guard audioReader.totalParagraphs > 0 else { return 0 }
        return min(1, max(0, Double(audioReader.currentParagraphIndex + 1) / Double(audioReader.totalParagraphs)))
    }

    private var displayedProgressFraction: Double { scrubFraction ?? liveProgressFraction }

    private var displayedElapsedSeconds: TimeInterval {
        let total = audioReader.totalDurationSeconds
        if let scrubFraction, total > 0 { return total * scrubFraction }
        return audioReader.elapsedDurationSeconds
    }

    private func formattedTime(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", clamped / 60, clamped % 60)
    }

    var body: some View {
        let total = audioReader.totalDurationSeconds
        let elapsed = displayedElapsedSeconds
        let remaining = max(0, total - elapsed)
        let isDragging = scrubFraction != nil

        VStack(spacing: 4) {
            GeometryReader { proxy in
                let width = max(1, proxy.size.width)
                let fillWidth = width * displayedProgressFraction
                let thumbSize: CGFloat = isDragging ? 14 : 10

                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.14)).frame(height: isDragging ? 6 : 4)
                    Capsule().fill(Color.orange).frame(width: max(4, fillWidth), height: isDragging ? 6 : 4)
                    Circle().fill(Color.orange).frame(width: thumbSize, height: thumbSize)
                        .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
                        .offset(x: min(max(0, fillWidth - thumbSize / 2), width - thumbSize))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard total > 0, !audioReader.isPreparingPlayback else { return }
                            scrubFraction = min(1, max(0, value.location.x / width))
                        }
                        .onEnded { value in
                            defer { scrubFraction = nil }
                            guard total > 0, !audioReader.isPreparingPlayback else { return }
                            audioReader.seek(toElapsedSeconds: total * min(1, max(0, value.location.x / width)))
                        }
                )
            }
            .frame(height: 24)

            HStack {
                Text(formattedTime(elapsed)).font(.caption2.monospacedDigit()).foregroundStyle(isDragging ? .orange : .secondary)
                Spacer()
                Text("-\(formattedTime(remaining))").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(formattedTime(elapsed)) of \(formattedTime(total))")
        .accessibilityAdjustableAction { direction in
            guard total > 0 else { return }
            audioReader.seek(toElapsedSeconds: elapsed + (direction == .increment ? 15 : -15))
        }
    }
}
