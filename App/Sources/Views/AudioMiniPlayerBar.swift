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

    var body: some View {
        if let title = audioReader.currentStoryTitle {
            HStack(spacing: 10) {
                Image(systemName: "waveform")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.caption.bold())
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text("Paragraph \(audioReader.currentParagraphIndex + 1) of \(max(1, audioReader.totalParagraphs))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if !audioReader.queue.isEmpty {
                            Text("• \(audioReader.queue.count) queued")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                }

                Spacer()

                Button { audioReader.cyclePlaybackSpeed() } label: {
                    Text(speedLabel)
                        .font(.caption2.bold().monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.16), in: Capsule())
                }
                .accessibilityLabel("Playback speed \(speedLabel)")

                Button { audioReader.skipBackwardParagraph() } label: {
                    Image(systemName: "gobackward.15")
                }
                .accessibilityLabel("Previous paragraph")

                Button { audioReader.togglePlayPause() } label: {
                    Image(systemName: audioReader.isPlaying ? "pause.fill" : "play.fill")
                }
                .accessibilityLabel(audioReader.isPlaying ? "Pause" : "Play")

                Button { audioReader.skipForwardParagraph() } label: {
                    Image(systemName: "goforward.15")
                }
                .accessibilityLabel("Next paragraph")

                Button { showVoicePicker = true } label: {
                    Image(systemName: "person.wave.2")
                }
                .accessibilityLabel("Choose voice")

                Button { audioReader.stop() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("Stop audio reader")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal)
            .padding(.bottom, 6)
            .sheet(isPresented: $showVoicePicker) {
                VoicePickerSheet()
            }
        }
    }
}

private struct VoicePickerSheet: View {
    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.dismiss) private var dismiss
    private let voices = AudioReaderController.availableVoices()

    var body: some View {
        NavigationStack {
            List {
                Section("Playback Speed") {
                    Picker("Speed", selection: Binding(
                        get: { audioReader.playbackSpeedMultiplier },
                        set: { audioReader.playbackSpeedMultiplier = $0 }
                    )) {
                        ForEach(AudioReaderController.speedPresets, id: \.self) { speed in
                            Text(String(format: "%.2g×", speed)).tag(speed)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    Text("Tip: Download Apple's Enhanced or Premium neural voices in iOS Settings → Accessibility → Spoken Content → Voices for Siri-grade offline narration.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("Available On-Device Voices") {
                    ForEach(voices, id: \.identifier) { voice in
                        Button {
                            audioReader.selectedVoiceIdentifier = voice.identifier
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(voice.name)
                                    Text(voice.language).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if voice.quality == .premium {
                                    Text("Premium").font(.caption2.bold()).foregroundStyle(.orange)
                                } else if voice.quality == .enhanced {
                                    Text("Enhanced").font(.caption2.bold()).foregroundStyle(.blue)
                                }
                                if audioReader.selectedVoiceIdentifier == voice.identifier {
                                    Image(systemName: "checkmark")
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
        }
    }
}
