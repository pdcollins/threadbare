import AudioReader
import SwiftUI
import UIKit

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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        FollowAlongTranscriptTextView(
            text: text,
            spokenRange: spokenRange,
            reduceMotion: reduceMotion
        )
        .frame(height: 112)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }
}

private struct FollowAlongTranscriptTextView: UIViewRepresentable {
    let text: String
    let spokenRange: NSRange?
    let reduceMotion: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.isEditable = false
        textView.isSelectable = false
        textView.isScrollEnabled = true
        textView.alwaysBounceVertical = true
        textView.showsVerticalScrollIndicator = true
        textView.backgroundColor = .clear
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        textView.textContainer.lineFragmentPadding = 0
        textView.adjustsFontForContentSizeCategory = true
        textView.delegate = context.coordinator
        context.coordinator.textView = textView
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.reduceMotion = reduceMotion
        let textChanged = coordinator.lastText != text
        let rangeChanged = coordinator.lastSpokenRange != spokenRange
        guard textChanged || rangeChanged else { return }

        let previousOffset = textView.contentOffset
        coordinator.lastText = text
        coordinator.lastSpokenRange = spokenRange
        textView.attributedText = Self.buildAttributedString(text: text, spokenRange: spokenRange)

        if textChanged {
            coordinator.cancelUserScrollResume()
            coordinator.isUserScrolling = false
            textView.setContentOffset(CGPoint(x: 0, y: -textView.adjustedContentInset.top), animated: false)
            if let spokenRange, spokenRange.location > 0 {
                coordinator.scrollToRange(spokenRange, in: textView, animated: false)
            }
        } else if coordinator.isUserScrolling {
            // Preserve user's manual scroll offset while they inspect surrounding text.
            textView.contentOffset = previousOffset
        } else if let spokenRange {
            coordinator.scrollToRange(spokenRange, in: textView, animated: !reduceMotion)
        }
    }

    private static func buildAttributedString(text: String, spokenRange: NSRange?) -> NSAttributedString {
        let baseFont = UIFont.preferredFont(forTextStyle: .subheadline)
        let boldFont = UIFont.systemFont(ofSize: baseFont.pointSize, weight: .semibold)
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 3

        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: baseFont,
                .foregroundColor: spokenRange == nil ? UIColor.label : UIColor.secondaryLabel,
                .paragraphStyle: paragraphStyle
            ]
        )

        let totalLen = (text as NSString).length
        if let range = spokenRange, range.length > 0, range.location >= 0, range.location < totalLen {
            let safeLen = min(range.length, totalLen - range.location)
            let safeRange = NSRange(location: range.location, length: safeLen)
            if safeRange.location > 0 {
                attributed.addAttribute(.foregroundColor, value: UIColor.label, range: NSRange(location: 0, length: safeRange.location))
            }
            attributed.addAttributes([
                .foregroundColor: UIColor.systemOrange,
                .font: boldFont
            ], range: safeRange)
        }
        return attributed
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        weak var textView: UITextView?
        var lastText: String = ""
        var lastSpokenRange: NSRange?
        var isUserScrolling = false
        var reduceMotion = false
        private var resumeTask: Task<Void, Never>?

        func cancelUserScrollResume() {
            resumeTask?.cancel()
            resumeTask = nil
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            isUserScrolling = true
            cancelUserScrollResume()
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                scheduleReturnToActiveText()
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            scheduleReturnToActiveText()
        }

        private func scheduleReturnToActiveText() {
            cancelUserScrollResume()
            resumeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2.2))
                guard let self, !Task.isCancelled, let textView = self.textView else { return }
                self.isUserScrolling = false
                if let range = self.lastSpokenRange {
                    self.scrollToRange(range, in: textView, animated: !self.reduceMotion)
                }
            }
        }

        func scrollToRange(_ range: NSRange, in textView: UITextView, animated: Bool) {
            let utf16Length = (textView.text as NSString).length
            guard utf16Length > 0 else { return }
            let clampedLoc = min(max(0, range.location), utf16Length)
            guard let position = textView.position(from: textView.beginningOfDocument, offset: clampedLoc) else { return }
            textView.layoutIfNeeded()
            let caret = textView.caretRect(for: position)
            guard !caret.isNull, !caret.isInfinite else { return }

            let minOffsetY = -textView.adjustedContentInset.top
            let maxOffsetY = max(minOffsetY, textView.contentSize.height - textView.bounds.height + textView.adjustedContentInset.bottom)
            let desiredY = min(maxOffsetY, max(minOffsetY, caret.midY - textView.bounds.height * 0.42))
            if abs(textView.contentOffset.y - desiredY) > 6 {
                textView.setContentOffset(CGPoint(x: 0, y: desiredY), animated: animated)
            }
        }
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
