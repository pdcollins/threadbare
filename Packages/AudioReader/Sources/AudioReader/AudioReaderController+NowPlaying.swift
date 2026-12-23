import AVFAudio
import Foundation
import MediaPlayer

extension AudioReaderController {
    /// Estimates 1.0x spoken duration for each paragraph (~175 words/min = 2.9 words/sec + brief pause).
    /// Using 1.0x base seconds lets iOS's Lock Screen timer scale smoothly with `PlaybackRate`.
    nonisolated public static func estimateParagraphDurations(for paragraphs: [String]) -> [TimeInterval] {
        paragraphs.map { paragraph in
            let words = paragraph.split(whereSeparator: \.isWhitespace).count
            return max(1.0, (Double(words) / 2.9) + 0.35)
        }
    }

    public var totalDurationSeconds: TimeInterval {
        paragraphDurations.reduce(0, +)
    }

    public var elapsedDurationSeconds: TimeInterval {
        guard !paragraphDurations.isEmpty else { return 0 }
        let clampedIndex = min(max(0, currentParagraphIndex), paragraphDurations.count - 1)
        let before = paragraphDurations[..<clampedIndex].reduce(0, +)
        let currentDuration = paragraphDurations[clampedIndex]
        let intraFraction: Double
        if let range = spokenRange, !currentParagraphText.isEmpty {
            let totalUTF16 = max(1, currentParagraphText.utf16.count)
            intraFraction = min(1.0, max(0.0, Double(range.location) / Double(totalUTF16)))
        } else {
            intraFraction = 0
        }
        return min(totalDurationSeconds, before + currentDuration * intraFraction)
    }

    public func seek(toElapsedSeconds target: TimeInterval) {
        guard !paragraphDurations.isEmpty else { return }
        let clamped = min(max(0, target), totalDurationSeconds)
        var accumulated: TimeInterval = 0
        var targetIndex = paragraphDurations.count - 1
        for (index, duration) in paragraphDurations.enumerated() {
            if clamped < accumulated + duration {
                targetIndex = index
                break
            }
            accumulated += duration
        }

        let wasPlaying = isPlaying
        synthesizer.stopSpeaking(at: .immediate)
        currentParagraphIndex = targetIndex
        currentParagraphText = paragraphs[targetIndex]
        spokenRange = nil
        saveCurrentPosition()
        if wasPlaying {
            speakCurrentParagraph()
        } else {
            updateNowPlayingInfo()
        }
    }

    internal func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.allowBluetoothA2DP])
        try? session.setActive(true)
    }

    internal func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skipForwardParagraph() }
            return .success
        }
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skipBackwardParagraph() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.playNextQueued() }
            return .success
        }
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in
                self?.seek(toElapsedSeconds: positionEvent.positionTime)
            }
            return .success
        }
    }

    internal func updateNowPlayingInfo() {
        guard let title = currentStoryTitle else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: "Threadbare Reader",
            MPMediaItemPropertyPlaybackDuration: totalDurationSeconds,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsedDurationSeconds,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackSpeedMultiplier) : 0.0
        ]
    }
}
