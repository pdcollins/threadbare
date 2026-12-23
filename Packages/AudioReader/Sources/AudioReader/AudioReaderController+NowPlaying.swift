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
        stopCurrentUtteranceOnly(deactivateSession: false)
        currentParagraphIndex = targetIndex
        currentParagraphText = paragraphs[targetIndex]

        let targetOffset = snappedWordOffset(in: currentParagraphText, fraction: intraFraction)
        resumeCharacterOffset = targetOffset
        spokenRange = NSRange(location: targetOffset, length: 0)
        saveCurrentPosition()

        if wasPlaying {
            speakCurrentParagraph(fromUTF16Offset: targetOffset, showPreparingIndicator: false)
        } else {
            updateNowPlayingInfo()
        }
    }

    internal func handleDidStart(token: UUID) {
        guard token == activeToken else { return }
        isPreparingPlayback = false
        isPlaying = true
        updateNowPlayingInfo()
    }

    internal func handleWillSpeakRange(token: UUID, range: NSRange) {
        guard token == activeToken else { return }
        if isPreparingPlayback {
            isPreparingPlayback = false
        }
        let absoluteLocation = activeUtteranceBaseOffset + range.location
        spokenRange = NSRange(location: absoluteLocation, length: range.length)
        resumeCharacterOffset = absoluteLocation
    }

    internal func handleDidFinish(token: UUID) {
        guard token == activeToken, isPlaying else { return }
        activeToken = nil
        resumeCharacterOffset = 0
        if currentParagraphIndex + 1 < paragraphs.count {
            currentParagraphIndex += 1
            speakCurrentParagraph(fromUTF16Offset: 0, showPreparingIndicator: false)
        } else if !queue.isEmpty {
            playNextQueued()
        } else {
            if let storyID = currentStoryID {
                savedPositions.removeValue(forKey: storyID)
                persistSavedPositions()
            }
            isPlaying = false
            isPreparingPlayback = false
            engine.stop(deactivateSession: false)
            updateNowPlayingInfo()
        }
    }

    internal func refreshLockScreenArtwork(storyID: Int, directory: URL?, domain: String?) {
        artworkTask?.cancel()
        currentArtwork = nil
        artworkTask = Task.detached(priority: .utility) { [weak self] in
            let artwork = LockScreenArtworkBuilder.buildArtwork(artworkDirectory: directory, sourceDomain: domain)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.currentStoryID == storyID else { return }
                self.currentArtwork = artwork
                if self.isPlaying || MPNowPlayingInfoCenter.default().nowPlayingInfo != nil {
                    self.updateNowPlayingInfo()
                }
            }
        }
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
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: currentSourceDomain ?? "Threadbare Reader",
            MPMediaItemPropertyPlaybackDuration: totalDurationSeconds,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsedDurationSeconds,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyPlaybackRate: (isPlaying && !isPreparingPlayback) ? Double(playbackSpeedMultiplier) : 0.0
        ]
        if let currentArtwork {
            info[MPMediaItemPropertyArtwork] = currentArtwork
        }
        let infoCenter = MPNowPlayingInfoCenter.default()
        infoCenter.nowPlayingInfo = info
        infoCenter.playbackState = (isPlaying && !isPreparingPlayback) ? .playing : .paused
    }

    internal func clearNowPlayingInfo() {
        let infoCenter = MPNowPlayingInfoCenter.default()
        infoCenter.playbackState = .stopped
        infoCenter.nowPlayingInfo = nil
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
}
