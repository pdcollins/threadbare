import AudioReader
import SwiftUI

struct AudioMiniPlayerBar: View {
    @Environment(AppContainer.self) private var container
    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isStandardCompactPhone) private var isStandardCompactPhone
    @State private var showVoicePicker = false
    @State private var isQueueExpanded = false
    @State private var isTranscriptExpanded = false
    @State private var queueEditMode: EditMode = .inactive

    private var speedLabel: String {
        let rate = audioReader.playbackSpeedMultiplier
        if rate == floor(rate) {
            return "\(Int(rate))×"
        }
        return String(format: "%.2g×", rate)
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

            VStack(spacing: 8) {
                if let notice = audioReader.playbackNotice {
                    AudioPlaybackNoticePill(message: notice) {
                        audioReader.dismissPlaybackNotice()
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, audioReader.isPlayerVisible ? 0 : (isStandardCompactPhone ? 64 : 16))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if audioReader.isPlayerVisible, let title = audioReader.currentStoryTitle {
                    playerCard(title: title)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .allowsHitTesting(audioReader.isPlayerVisible || audioReader.playbackNotice != nil)
        .animation(reduceMotion ? nil : glideAnimation, value: audioReader.isPlayerVisible)
        .animation(reduceMotion ? nil : glideAnimation, value: isQueueExpanded)
        .animation(reduceMotion ? nil : glideAnimation, value: isTranscriptExpanded)
        .animation(reduceMotion ? nil : glideAnimation, value: audioReader.playbackNotice)
        .onChange(of: audioReader.isPlayerVisible) { _, visible in
            if !visible {
                isQueueExpanded = false
                isTranscriptExpanded = false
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
            } else if isTranscriptExpanded, !audioReader.currentParagraphText.isEmpty {
                AudioLiveTranscriptSection(
                    text: audioReader.currentParagraphText,
                    spokenRange: audioReader.spokenRange
                )
                Divider()
            }
            VStack(spacing: 10) {
                headerRow(title: title)
                AudioScrubbableTimeline()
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
                        Label("Return to Post", systemImage: "doc.text")
                    }
                    if sourceStoryID < 100_000_000 {
                        Button {
                            collapseQueue()
                            container.navigateToStory(id: sourceStoryID, openComments: true)
                        } label: {
                            Label("Return to Comments", systemImage: "bubble.left.and.bubble.right")
                        }
                    }
                } label: {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .font(.system(size: 24))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 40)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Return to post or comments")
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
            .accessibilityIdentifier("qa.audio.close")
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
    var controlsRow: some View {
        HStack(spacing: 6) {
            Button {
                audioReader.cyclePlaybackSpeed()
                container.markSyncedSettingsModified()
            } label: {
                Text(speedLabel)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .frame(minWidth: 46, minHeight: 36)
                    .padding(.horizontal, 8)
                    .background(Color.primary.opacity(0.10), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Playback speed \(speedLabel)")
            .accessibilityIdentifier("qa.audio.speed")

            AudioSleepTimerButton()

            Spacer(minLength: 4)
            transportButtons
            Spacer(minLength: 4)

            Button {
                withAnimation(reduceMotion ? nil : glideAnimation) {
                    isQueueExpanded = false
                    isTranscriptExpanded.toggle()
                }
            } label: {
                Image(systemName: isTranscriptExpanded ? "text.quote" : "quote.bubble")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isTranscriptExpanded ? .orange : .primary)
                    .frame(width: 36, height: 36)
                    .background(isTranscriptExpanded ? Color.orange.opacity(0.16) : Color.primary.opacity(0.10), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isTranscriptExpanded ? "Hide live transcript" : "Show live transcript")
            .accessibilityIdentifier("qa.audio.transcript")

            Button { showVoicePicker = true } label: {
                Image(systemName: "person.wave.2")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 38, height: 36)
                    .background(Color.primary.opacity(0.10), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Choose voice and speed")
            .accessibilityIdentifier("qa.audio.voice")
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
            .accessibilityIdentifier("qa.audio.prev")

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
            .accessibilityIdentifier("qa.audio.playPause")

            Button { audioReader.skipForwardParagraph() } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Next paragraph")
            .accessibilityIdentifier("qa.audio.next")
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
