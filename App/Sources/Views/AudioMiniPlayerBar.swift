import AudioReader
import AVFAudio
import SwiftUI

struct AudioMiniPlayerBar: View {
    @Environment(AudioReaderController.self) private var audioReader
    @State private var showVoicePicker = false

    private var speedLabel: String {
        let rate = audioReader.playbackSpeedMultiplier
        if rate == floor(rate) {
            return "\(Int(rate))×"
        }
        return String(format: "%.2g×", rate)
    }

    private var progressFraction: Double {
        let total = max(1, audioReader.totalParagraphs)
        return min(1, max(0, Double(audioReader.currentParagraphIndex + 1) / Double(total)))
    }

    var body: some View {
        if let title = audioReader.currentStoryTitle {
            VStack(spacing: 0) {
                progressBar
                VStack(spacing: 12) {
                    headerRow(title: title)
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
            .shadow(color: .black.opacity(0.22), radius: 14, x: 0, y: 6)
            .frame(maxWidth: 560)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity)
            .sheet(isPresented: $showVoicePicker) {
                VoicePickerSheet()
            }
        }
    }

    private var progressBar: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                Rectangle()
                    .fill(Color.orange)
                    .frame(width: proxy.size.width * progressFraction)
                    .animation(.easeInOut(duration: 0.2), value: progressFraction)
            }
        }
        .frame(height: 3)
    }

    private func headerRow(title: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.orange)
                .frame(width: 36, height: 36)
                .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text("Paragraph \(audioReader.currentParagraphIndex + 1) of \(max(1, audioReader.totalParagraphs))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    if !audioReader.queue.isEmpty {
                        Text("· \(audioReader.queue.count) queued")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                }
            }

            Spacer(minLength: 8)

            Button { audioReader.stop() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 24))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop audio reader")
        }
    }

    private var controlsRow: some View {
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
                    Image(systemName: audioReader.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.white)
                        .offset(x: audioReader.isPlaying ? 0 : 1.5)
                        .frame(width: 46, height: 46)
                        .background(Color.orange, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(audioReader.isPlaying ? "Pause" : "Play")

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
}

private struct VoicePickerSheet: View {
    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var voices: [AVSpeechSynthesisVoice] = AudioReaderController.availableVoices()

    private var activeVoiceID: String? {
        audioReader.selectedVoiceIdentifier ?? voices.first?.identifier
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Playback Speed") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(AudioReaderController.speedPresets, id: \.self) { speed in
                                let isSelected = abs(audioReader.playbackSpeedMultiplier - speed) < 0.05
                                Button {
                                    audioReader.setPlaybackSpeed(speed)
                                } label: {
                                    Text(speed == floor(speed) ? "\(Int(speed))×" : String(format: "%.2g×", speed))
                                        .font(.subheadline.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(isSelected ? .white : .primary)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 8)
                                        .background(
                                            isSelected ? Color.orange : Color.primary.opacity(0.10),
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section {
                    Text(
                        "Tip: Download Apple's Enhanced or Premium voices in iOS Settings → Accessibility → Read & Speak → Voices for Siri-grade offline narration."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Section("Available On-Device Voices") {
                    ForEach(voices, id: \.identifier) { voice in
                        Button {
                            audioReader.selectVoice(voice.identifier)
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(voice.name)
                                    Text(voice.language)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if voice.quality == .premium {
                                    Text("Premium")
                                        .font(.caption2.bold())
                                        .foregroundStyle(.orange)
                                } else if voice.quality == .enhanced {
                                    Text("Enhanced")
                                        .font(.caption2.bold())
                                        .foregroundStyle(.blue)
                                }
                                if activeVoiceID == voice.identifier {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Audio Reader Voice")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear { voices = AudioReaderController.availableVoices() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    voices = AudioReaderController.availableVoices()
                }
            }
        }
    }
}
