import AudioReader
import SwiftUI

struct AudioMiniPlayerBar: View {
    @Environment(AppContainer.self) private var container
    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isStandardCompactPhone) private var isStandardCompactPhone
    @State private var showVoicePicker = false
    @State private var isQueueExpanded = false
    @State private var queueEditMode: EditMode = .inactive
    @State private var scrubFraction: Double?

    private var speedLabel: String {
        let rate = audioReader.playbackSpeedMultiplier
        if rate == floor(rate) {
            return "\(Int(rate))×"
        }
        return String(format: "%.2g×", rate)
    }

    private var liveProgressFraction: Double {
        let total = audioReader.totalDurationSeconds
        if total > 0 {
            return min(1, max(0, audioReader.elapsedDurationSeconds / total))
        }
        guard audioReader.totalParagraphs > 0 else { return 0 }
        return min(1, max(0, Double(audioReader.currentParagraphIndex + 1) / Double(audioReader.totalParagraphs)))
    }

    private var displayedProgressFraction: Double {
        scrubFraction ?? liveProgressFraction
    }

    private var displayedElapsedSeconds: TimeInterval {
        let total = audioReader.totalDurationSeconds
        if let scrubFraction, total > 0 {
            return total * scrubFraction
        }
        return audioReader.elapsedDurationSeconds
    }

    private func formattedTime(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded()))
        let mins = clamped / 60
        let secs = clamped % 60
        return String(format: "%d:%02d", mins, secs)
    }

    private var glideAnimation: Animation {
        .spring(response: 0.34, dampingFraction: 0.88, blendDuration: 0.08)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if audioReader.isPlayerVisible && isQueueExpanded {
                Color.black.opacity(0.28)
                    .ignoresSafeArea()
                    .onTapGesture { collapseQueue() }
                    .transition(.opacity)
            }

            if audioReader.isPlayerVisible, let title = audioReader.currentStoryTitle {
                playerCard(title: title)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .allowsHitTesting(audioReader.isPlayerVisible)
        .animation(reduceMotion ? nil : glideAnimation, value: audioReader.isPlayerVisible)
        .animation(reduceMotion ? nil : glideAnimation, value: isQueueExpanded)
        .onChange(of: audioReader.isPlayerVisible) { _, visible in
            if !visible {
                isQueueExpanded = false
                queueEditMode = .inactive
            }
        }
        .onChange(of: audioReader.queue.count) { _, count in
            if count <= 1 {
                queueEditMode = .inactive
            }
        }
        .sheet(isPresented: $showVoicePicker) {
            VoicePickerSheet()
        }
    }

    private func playerCard(title: String) -> some View {
        VStack(spacing: 0) {
            if isQueueExpanded {
                AudioQueueDrawerSection(
                    editMode: $queueEditMode,
                    reduceMotion: reduceMotion,
                    onCollapse: { collapseQueue() }
                )
                Divider()
            }
            VStack(spacing: 10) {
                headerRow(title: title)
                scrubbableTimeline
                controlsRow
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.24), radius: 16, x: 0, y: 6)
        .frame(maxWidth: 560)
        .padding(.horizontal, 12)
        .padding(.bottom, isStandardCompactPhone ? 58 : 8)
        .frame(maxWidth: .infinity)
    }

    private func headerRow(title: String) -> some View {
        HStack(spacing: 8) {
            Button { toggleQueue() } label: {
                titleHeaderLabel(title: title)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isQueueExpanded ? "Collapse audio queue" : "Expand audio queue")

            if let sourceStoryID = audioReader.currentSourceStoryID {
                Menu {
                    Button {
                        collapseQueue()
                        container.navigateToStory(id: sourceStoryID, openComments: false)
                    } label: {
                        Label("Return to Article", systemImage: "doc.text")
                    }
                    Button {
                        collapseQueue()
                        container.navigateToStory(id: sourceStoryID, openComments: true)
                    } label: {
                        Label("Return to Comments", systemImage: "bubble.left.and.bubble.right")
                    }
                } label: {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .font(.system(size: 24))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 40)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Return to article or comments")
            }

            Button {
                isQueueExpanded = false
                audioReader.dismissPlayer()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 24))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close audio player")
        }
    }

    private func titleHeaderLabel(title: String) -> some View {
        HStack(spacing: 12) {
            artworkThumbnail
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isQueueExpanded ? 180 : 0))
                }
                HStack(spacing: 6) {
                    if audioReader.isPreparingPlayback {
                        Text(audioReader.preparingStatusText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.orange)
                    } else {
                        Text("\(audioReader.currentUnitLabel) \(audioReader.currentUnitNumber) of \(max(1, audioReader.totalUnits))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    if !audioReader.queue.isEmpty {
                        Text("· \(audioReader.queue.count) queued")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                }
            }
            Spacer(minLength: 4)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var artworkThumbnail: some View {
        if let artworkImage = audioReader.currentArtworkImage {
            Image(uiImage: artworkImage)
                .resizable()
                .scaledToFill()
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                )
                .accessibilityHidden(true)
        } else {
            Image(systemName: "waveform")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.orange)
                .frame(width: 40, height: 40)
                .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
        }
    }
}

private extension AudioMiniPlayerBar {
    var scrubbableTimeline: some View {
        let total = audioReader.totalDurationSeconds
        let elapsed = displayedElapsedSeconds
        let remaining = max(0, total - elapsed)
        let isDragging = scrubFraction != nil

        return VStack(spacing: 4) {
            GeometryReader { proxy in
                let width = max(1, proxy.size.width)
                let fillWidth = width * displayedProgressFraction
                let thumbSize: CGFloat = isDragging ? 14 : 10

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.14))
                        .frame(height: isDragging ? 6 : 4)
                    Capsule()
                        .fill(Color.orange)
                        .frame(width: max(4, fillWidth), height: isDragging ? 6 : 4)
                    Circle()
                        .fill(Color.orange)
                        .frame(width: thumbSize, height: thumbSize)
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
                            let fraction = min(1, max(0, value.location.x / width))
                            audioReader.seek(toElapsedSeconds: total * fraction)
                        }
                )
            }
            .frame(height: 24)

            HStack {
                Text(formattedTime(elapsed))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(isDragging ? .orange : .secondary)
                Spacer()
                Text("-\(formattedTime(remaining))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(formattedTime(elapsed)) of \(formattedTime(total))")
        .accessibilityAdjustableAction { direction in
            guard total > 0 else { return }
            let delta: TimeInterval = direction == .increment ? 15 : -15
            audioReader.seek(toElapsedSeconds: elapsed + delta)
        }
    }

    var controlsRow: some View {
        HStack(spacing: 0) {
            Button { audioReader.cyclePlaybackSpeed() } label: {
                Text(speedLabel)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .frame(minWidth: 52, minHeight: 38)
                    .padding(.horizontal, 10)
                    .background(Color.primary.opacity(0.10), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Playback speed \(speedLabel)")

            Spacer()
            transportButtons
            Spacer()

            Button { showVoicePicker = true } label: {
                Image(systemName: "person.wave.2")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 38)
                    .background(Color.primary.opacity(0.10), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Choose voice and speed")
        }
    }

    var transportButtons: some View {
        HStack(spacing: 14) {
            Button { audioReader.skipBackwardParagraph() } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Previous paragraph")

            Button { audioReader.togglePlayPause() } label: {
                if audioReader.isPreparingPlayback {
                    AudioPreparingPlayRing()
                        .frame(width: 46, height: 46)
                        .contentShape(Circle())
                } else {
                    Image(systemName: audioReader.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.white)
                        .offset(x: audioReader.isPlaying ? 0 : 1.5)
                        .frame(width: 46, height: 46)
                        .background(Color.orange, in: Circle())
                        .contentShape(Circle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                audioReader.isPreparingPlayback
                    ? "Preparing audio playback, tap to cancel"
                    : (audioReader.isPlaying ? "Pause" : "Play")
            )

            Button { audioReader.skipForwardParagraph() } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Next paragraph")
        }
    }

    func toggleQueue() {
        withAnimation(reduceMotion ? nil : glideAnimation) {
            isQueueExpanded.toggle()
            if !isQueueExpanded {
                queueEditMode = .inactive
            }
        }
    }

    func collapseQueue() {
        withAnimation(reduceMotion ? nil : glideAnimation) {
            isQueueExpanded = false
            queueEditMode = .inactive
        }
    }
}
