import Foundation
import MediaPlayer

public extension AudioReaderController {
    func moveQueueItems(fromOffsets source: IndexSet, toOffset destination: Int) {
        var reordered = queue
        var moving: [AudioQueueItem] = []
        for idx in source.sorted(by: >) {
            moving.insert(reordered.remove(at: idx), at: 0)
        }
        let adjustedDest = destination - source.filter { $0 < destination }.count
        let clampedDest = min(max(0, adjustedDest), reordered.count)
        reordered.insert(contentsOf: moving, at: clampedDest)
        queue = reordered
        persistQueue()
    }

    func removeQueueItems(atOffsets offsets: IndexSet) {
        for idx in offsets.sorted(by: >) where queue.indices.contains(idx) {
            queue.remove(at: idx)
        }
        persistQueue()
    }

    func removeQueueItem(id: UUID) {
        queue.removeAll { $0.id == id }
        persistQueue()
    }

    func clearQueue() {
        queue.removeAll()
        persistQueue()
    }

    func selectQueuedItem(id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        guard !queue[index].isLoading else { return }
        let item = queue.remove(at: index)
        persistQueue()
        loadItem(item, autoplay: isPlaying, startFromBeginning: true)
    }

    func setPlaybackSpeed(_ multiplier: Float) {
        playbackSpeedMultiplier = multiplier
        if isPlaying && !segments.isEmpty {
            speakCurrentParagraph(fromUTF16Offset: resumeCharacterOffset, showPreparingIndicator: true)
        } else if currentStoryTitle != nil {
            updateNowPlayingInfo()
        }
    }

    func selectVoice(_ identifier: String?) {
        selectedVoiceIdentifier = identifier
        if isPlaying && !segments.isEmpty {
            speakCurrentParagraph(fromUTF16Offset: resumeCharacterOffset, showPreparingIndicator: true)
        }
    }

    func cyclePlaybackSpeed() {
        if let idx = Self.speedPresets.firstIndex(where: { abs($0 - playbackSpeedMultiplier) < 0.05 }) {
            let nextIndex = (idx + 1) % Self.speedPresets.count
            setPlaybackSpeed(Self.speedPresets[nextIndex])
        } else {
            setPlaybackSpeed(1.0)
        }
    }

    func resume() {
        guard currentStoryTitle != nil, !segments.isEmpty else { return }
        if segments.count > 1,
           currentParagraphIndex >= segments.count - 1,
           resumeCharacterOffset >= max(0, currentParagraphText.utf16.count - 1) {
            currentParagraphIndex = 0
            currentParagraphText = segments[0].text
            syncUnitCounters()
            resumeCharacterOffset = 0
            spokenRange = nil
        }
        speakCurrentParagraph(fromUTF16Offset: resumeCharacterOffset, showPreparingIndicator: true)
    }

    func pause() {
        guard isPlaying || isPreparingPlayback else { return }
        activeLoadTask?.cancel()
        if let range = spokenRange {
            resumeCharacterOffset = range.location
        }
        stopCurrentUtteranceOnly(deactivateSession: false)
        saveCurrentPosition()
        persistActiveItem()
        updateNowPlayingInfo()
    }

    func togglePlayPause() {
        if isPlaying || isPreparingPlayback {
            pause()
        } else {
            resume()
        }
    }

    /// Jumps to the next paragraph (for articles) or the next top-level comment chain (for comments).
    func skipForwardParagraph() {
        guard !segments.isEmpty else { return }
        let currentChain = segments[min(currentParagraphIndex, segments.count - 1)].chainIndex
        if let nextIndex = segments.indices.first(where: { $0 > currentParagraphIndex && segments[$0].chainIndex != currentChain }) {
            jumpToSegment(index: nextIndex)
        } else {
            playNextQueued()
        }
    }

    /// Jumps to the previous paragraph (for articles) or the start of the current / previous comment chain.
    func skipBackwardParagraph() {
        guard currentParagraphIndex > 0, !segments.isEmpty else { return }
        let currentChain = segments[currentParagraphIndex].chainIndex
        let chainStart = segments.firstIndex(where: { $0.chainIndex == currentChain }) ?? currentParagraphIndex
        if currentParagraphIndex > chainStart {
            jumpToSegment(index: chainStart)
            return
        }
        let prevChain = segments[chainStart - 1].chainIndex
        let prevStart = segments.firstIndex(where: { $0.chainIndex == prevChain }) ?? (chainStart - 1)
        jumpToSegment(index: prevStart)
    }

    func playNextQueued() {
        guard let readyIndex = queue.firstIndex(where: { !$0.isLoading }) else {
            if let storyID = currentStoryID {
                savedPositions.removeValue(forKey: storyID)
                persistSavedPositions()
            }
            stopCurrentUtteranceOnly(deactivateSession: false)
            resumeCharacterOffset = 0
            updateNowPlayingInfo()
            return
        }
        let next = queue.remove(at: readyIndex)
        persistQueue()
        loadItem(next, autoplay: true, startFromBeginning: true)
    }

    private func jumpToSegment(index: Int) {
        let wasPlaying = isPlaying
        stopCurrentUtteranceOnly(deactivateSession: false)
        currentParagraphIndex = index
        currentParagraphText = segments[index].text
        syncUnitCounters()
        spokenRange = nil
        resumeCharacterOffset = 0
        saveCurrentPosition()
        persistActiveItem()
        if wasPlaying {
            speakCurrentParagraph(fromUTF16Offset: 0, showPreparingIndicator: false)
        } else {
            updateNowPlayingInfo()
        }
    }
}

extension AudioReaderController {
    /// Estimates 1.0x spoken duration for each segment (~175 words/min = 2.9 words/sec + brief pause).
    nonisolated public static func estimateParagraphDurations(for paragraphs: [String]) -> [TimeInterval] {
        paragraphs.map { paragraph in
            let words = paragraph.split(whereSeparator: \.isWhitespace).count
            return max(1.0, (Double(words) / 2.9) + 0.35)
        }
    }

    public var elapsedDurationSeconds: TimeInterval {
        let currentIdx = currentParagraphIndex
        let range = spokenRange
        let text = currentParagraphText
        let total = totalDurationSeconds
        guard !paragraphDurations.isEmpty, total > 0 else { return 0 }
        let clampedIndex = min(max(0, currentIdx), paragraphDurations.count - 1)
        let before = paragraphDurations[..<clampedIndex].reduce(0, +)
        let currentDuration = paragraphDurations[clampedIndex]
        let intraFraction: Double
        if let range, !text.isEmpty {
            let totalUTF16 = max(1, text.utf16.count)
            intraFraction = min(1.0, max(0.0, Double(range.location) / Double(totalUTF16)))
        } else {
            intraFraction = 0
        }
        return min(total, before + currentDuration * intraFraction)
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
        currentParagraphText = segments[targetIndex].text
        syncUnitCounters()

        let targetOffset = snappedWordOffset(in: currentParagraphText, fraction: intraFraction)
        resumeCharacterOffset = targetOffset
        spokenRange = NSRange(location: targetOffset, length: 0)
        saveCurrentPosition()
        persistActiveItem()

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
        if isPreparingPlayback { isPreparingPlayback = false }
        let absoluteLocation = activeUtteranceBaseOffset + range.location
        spokenRange = NSRange(location: absoluteLocation, length: range.length)
        resumeCharacterOffset = absoluteLocation
    }

    internal func handleDidFinish(token: UUID) {
        guard token == activeToken, isPlaying else { return }
        activeToken = nil
        resumeCharacterOffset = 0
        if currentParagraphIndex + 1 < segments.count {
            currentParagraphIndex += 1
            speakCurrentParagraph(fromUTF16Offset: 0, showPreparingIndicator: false)
        } else if sleepTimerOption == .endOfArticle {
            cancelSleepTimer()
            if let storyID = currentStoryID {
                savedPositions.removeValue(forKey: storyID)
                persistSavedPositions()
            }
            stopCurrentUtteranceOnly(deactivateSession: true)
            updateNowPlayingInfo()
            showPlaybackNotice("Sleep timer paused playback at end of post.")
        } else if !queue.isEmpty {
            playNextQueued()
        } else {
            if let storyID = currentStoryID {
                savedPositions.removeValue(forKey: storyID)
                persistSavedPositions()
            }
            currentParagraphIndex = 0
            currentParagraphText = segments.first?.text ?? ""
            syncUnitCounters()
            spokenRange = nil
            resumeCharacterOffset = 0
            isPlaying = false
            isPreparingPlayback = false
            engine.stop(deactivateSession: false)
            persistActiveItem()
            updateNowPlayingInfo()
        }
    }

    internal func refreshLockScreenArtwork(storyID: Int, directory: URL?, domain: String?) {
        artworkTask?.cancel()
        currentArtwork = nil
        currentArtworkImage = nil
        artworkTask = Task.detached(priority: .utility) { [weak self] in
            let bundle = LockScreenArtworkBuilder.buildArtworkBundle(artworkDirectory: directory, sourceDomain: domain)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.currentStoryID == storyID else { return }
                self.currentArtworkImage = bundle.image
                self.currentArtwork = bundle.artwork
                if self.isPlaying || MPNowPlayingInfoCenter.default().nowPlayingInfo != nil {
                    self.updateNowPlayingInfo()
                }
            }
        }
    }

    internal func configureRemoteCommandsIfNeeded() {
        guard !didConfigureRemoteCommands else { return }
        didConfigureRemoteCommands = true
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
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(toElapsedSeconds: positionEvent.positionTime) }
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
        if let currentArtwork { info[MPMediaItemPropertyArtwork] = currentArtwork }
        let infoCenter = MPNowPlayingInfoCenter.default()
        infoCenter.nowPlayingInfo = info
    }

    internal func clearNowPlayingInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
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
            if let storyID = Int(key) { decoded[storyID] = value }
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
