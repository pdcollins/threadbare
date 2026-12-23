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
        var intraFraction: Double = 0
        for (index, duration) in paragraphDurations.enumerated() {
            if clamped < accumulated + duration {
                targetIndex = index
                intraFraction = duration > 0 ? min(1, max(0, (clamped - accumulated) / duration)) : 0
                break
            }
            accumulated += duration
        }

        let wasPlaying = isPlaying
        stopCurrentUtteranceOnly()
        currentParagraphIndex = targetIndex
        currentParagraphText = paragraphs[targetIndex]

        let targetOffset = snappedWordOffset(in: currentParagraphText, fraction: intraFraction)
        resumeCharacterOffset = targetOffset
        spokenRange = NSRange(location: targetOffset, length: 0)
        saveCurrentPosition()

        if wasPlaying {
            speakCurrentParagraph(fromUTF16Offset: targetOffset)
        } else {
            updateNowPlayingInfo()
        }
    }

    internal func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        // Note: `.allowBluetoothA2DP` is invalid for `.playback` and throws OSStatus -50;
        // `.playback` automatically routes to Bluetooth A2DP & AirPlay without extra options.
        try? session.setCategory(.playback, mode: .spokenAudio, options: [])
        try? session.setActive(true)
    }

    /// Runs a zero-amplitude looping WAV on `.playback` while speech is active so iOS MediaRemote
    /// grants Threadbare true Now Playing ownership (enabling Lock Screen Play/Pause, scrubbing, & live timer).
    internal func startSilentKeepAlive() {
        if let existing = silentKeepAlivePlayer {
            if !existing.isPlaying { existing.play() }
            return
        }
        let wavData = Self.makeSilentWAVData(durationSeconds: 1.0, sampleRate: 8_000)
        guard let player = try? AVAudioPlayer(data: wavData, fileTypeHint: AVFileType.wav.rawValue) else { return }
        player.numberOfLoops = -1
        player.volume = 0.0
        player.prepareToPlay()
        player.play()
        silentKeepAlivePlayer = player
    }

    internal func stopSilentKeepAlive() {
        silentKeepAlivePlayer?.stop()
        silentKeepAlivePlayer = nil
    }

    internal func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }

        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skipForwardParagraph() }
            return .success
        }

        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skipBackwardParagraph() }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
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
            clearNowPlayingInfo()
            return
        }
        let infoCenter = MPNowPlayingInfoCenter.default()
        infoCenter.nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: "Threadbare Reader",
            MPMediaItemPropertyPlaybackDuration: totalDurationSeconds,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsedDurationSeconds,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackSpeedMultiplier) : 0.0
        ]
        infoCenter.playbackState = isPlaying ? .playing : .paused
    }

    internal func clearNowPlayingInfo() {
        let infoCenter = MPNowPlayingInfoCenter.default()
        infoCenter.playbackState = .stopped
        infoCenter.nowPlayingInfo = nil
    }

    private func snappedWordOffset(in text: String, fraction: Double) -> Int {
        guard fraction > 0.05, !text.isEmpty else { return 0 }
        let approx = Int(Double(text.utf16.count) * fraction)
        guard let utf16Idx = text.utf16.index(text.utf16.startIndex, offsetBy: approx, limitedBy: text.utf16.endIndex),
              let strIdx = utf16Idx.samePosition(in: text) else {
            return 0
        }
        if let spaceIdx = text[strIdx...].firstIndex(where: \.isWhitespace) {
            let nextIdx = text.index(after: spaceIdx)
            if nextIdx < text.endIndex {
                return text.utf16.distance(from: text.utf16.startIndex, to: nextIdx.samePosition(in: text.utf16) ?? text.utf16.startIndex)
            }
        }
        return 0
    }

    private static func makeSilentWAVData(durationSeconds: Double, sampleRate: Int) -> Data {
        let numSamples = Int(durationSeconds * Double(sampleRate))
        let dataSize = UInt32(numSamples * 2) // 16-bit mono PCM
        let chunkSize = UInt32(36 + dataSize)
        var data = Data(capacity: 44 + Int(dataSize))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var littleEndianValue = value.littleEndian
            withUnsafeBytes(of: &littleEndianValue) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(UInt16(1)) // Mono
        appendLE(UInt32(sampleRate))
        appendLE(UInt32(sampleRate * 2))
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }

    internal func saveCurrentPosition() {
        guard let storyID = currentStoryID, storyID != 0 else { return }
        savedPositions[storyID] = currentParagraphIndex
        persistSavedPositions()
    }

    internal func loadSavedPositions() {
        guard let raw = UserDefaults.standard.dictionary(forKey: savedPositionsKey) as? [String: Int] else { return }
        var decoded: [Int: Int] = [:]
        for (key, value) in raw {
            if let storyID = Int(key) {
                decoded[storyID] = value
            }
        }
        savedPositions = decoded
    }

    internal func persistSavedPositions() {
        let trimmed = savedPositions.count > 200
            ? Dictionary(uniqueKeysWithValues: savedPositions.prefix(200).map { ($0.key, $0.value) })
            : savedPositions
        let encoded = Dictionary(uniqueKeysWithValues: trimmed.map { (String($0.key), $0.value) })
        UserDefaults.standard.set(encoded, forKey: savedPositionsKey)
    }
}

internal final class SpeechDelegateProxy: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    var onWillSpeakRange: ((AVSpeechUtterance, NSRange) -> Void)?
    var onDidFinish: ((AVSpeechUtterance) -> Void)?

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        onWillSpeakRange?(utterance, characterRange)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        onDidFinish?(utterance)
    }
}
