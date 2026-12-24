import AudioReader
import AVFAudio
import SwiftUI

/// Smoothly filling orange progress ring shown in place of the Play button while the neural voice
/// warms up on the background audio queue (keeps the rest of the app 100% responsive).
struct AudioPreparingPlayRing: View {
    @State private var fillProgress: CGFloat = 0.08

    var body: some View {
        ZStack {
            Circle().fill(Color.orange.opacity(0.14))
            Circle().stroke(Color.orange.opacity(0.28), lineWidth: 3).padding(2)
            Circle()
                .trim(from: 0, to: fillProgress)
                .stroke(Color.orange, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(2)
            Image(systemName: "waveform")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.orange)
        }
        .onAppear {
            fillProgress = 0.08
            withAnimation(.easeOut(duration: 3.0)) { fillProgress = 0.92 }
        }
    }
}

struct AudioQueueDrawerSection: View {
    @Environment(AudioReaderController.self) private var audioReader
    @Binding var editMode: EditMode
    let reduceMotion: Bool
    let onCollapse: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            queueHeader
            if audioReader.queue.isEmpty {
                emptyQueueView
            } else {
                queueListView
            }
        }
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private var queueHeader: some View {
        HStack {
            Label("Up Next", systemImage: "list.bullet")
                .font(.subheadline.weight(.semibold))
            if !audioReader.queue.isEmpty {
                Text("(\(audioReader.queue.count))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if audioReader.queue.count > 1 {
                Button(editMode == .active ? "Done" : "Reorder") {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        editMode = editMode == .active ? .inactive : .active
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
            }
            if !audioReader.queue.isEmpty {
                Button("Clear") {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        audioReader.clearQueue()
                        editMode = .inactive
                    }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.leading, 8)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var emptyQueueView: some View {
        VStack(spacing: 4) {
            Text("Queue is empty")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            Text("Use Listen → Add to Queue on any post.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .padding(.horizontal, 16)
    }

    private var queueListView: some View {
        List {
            ForEach(audioReader.queue) { item in
                queueRow(for: item)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 14))
            }
            .onMove { source, destination in
                audioReader.moveQueueItems(fromOffsets: source, toOffset: destination)
            }
            .onDelete { offsets in
                audioReader.removeQueueItems(atOffsets: offsets)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.editMode, $editMode)
        .frame(height: min(240, max(64, CGFloat(audioReader.queue.count) * 56)))
    }

    private func queueRow(for item: AudioQueueItem) -> some View {
        HStack(spacing: 10) {
            if item.isLoading {
                let isProcessing = (item.loadingStatus ?? "").localizedCaseInsensitiveContains("process")
                ProgressView()
                    .controlSize(.small)
                    .tint(isProcessing ? .blue : .orange)
                    .frame(width: 24, height: 24)
            }

            Button {
                guard !item.isLoading else { return }
                audioReader.selectQueuedItem(id: item.id)
                onCollapse()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.storyTitle)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(item.isLoading ? .secondary : .primary)
                        .lineLimit(1)
                    queueRowSubtitle(for: item)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(item.isLoading)

            if editMode != .active {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        audioReader.removeQueueItem(id: item.id)
                    }
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 18))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove \(item.storyTitle) from queue")
            }
        }
    }

    @ViewBuilder
    private func queueRowSubtitle(for item: AudioQueueItem) -> some View {
        if item.isLoading {
            let isProcessing = (item.loadingStatus ?? "").localizedCaseInsensitiveContains("process")
            Text(item.loadingStatus ?? "Downloading...")
                .font(.caption2.weight(.medium))
                .foregroundStyle(isProcessing ? .blue : .orange)
        } else {
            Text("~\(item.estimatedMinutes) min listen")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

struct VoicePickerSheet: View {
    @Environment(AppContainer.self) private var container
    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var voices: [AVSpeechSynthesisVoice] = []

    private var displayedVoices: [AVSpeechSynthesisVoice] {
        voices.isEmpty ? audioReader.availableVoicesCache : voices
    }

    private var activeVoiceID: String? {
        audioReader.selectedVoiceIdentifier ?? displayedVoices.first?.identifier
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Playback Speed") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(AudioReaderController.speedPresets, id: \.self) { speed in
                                speedChip(speed)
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
                    ForEach(displayedVoices, id: \.identifier) { voice in
                        voiceRow(voice)
                    }
                }
            }
            .navigationTitle("Audio Reader Voice")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                if !audioReader.availableVoicesCache.isEmpty {
                    voices = audioReader.availableVoicesCache
                } else {
                    voices = await AudioReaderController.loadAvailableVoices()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task {
                        voices = await AudioReaderController.loadAvailableVoices()
                    }
                }
            }
        }
    }

    private func speedChip(_ speed: Float) -> some View {
        let isSelected = abs(audioReader.playbackSpeedMultiplier - speed) < 0.05
        return Button {
            audioReader.setPlaybackSpeed(speed)
            container.markSyncedSettingsModified()
        } label: {
            Text(speed == floor(speed) ? "\(Int(speed))×" : String(format: "%.2g×", speed))
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(isSelected ? .white : .primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(isSelected ? Color.orange : Color.primary.opacity(0.10), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func voiceRow(_ voice: AVSpeechSynthesisVoice) -> some View {
        Button {
            audioReader.selectVoice(voice.identifier)
            container.markSyncedSettingsModified()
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
