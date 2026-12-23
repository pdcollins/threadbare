import AVFAudio
import Foundation
import HNCore
import MediaPlayer
import Observation

public struct AudioQueueItem: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let storyID: Int
    public let storyTitle: String
    public let plainText: String
    public let sourceDomain: String?
    public let artworkDirectory: URL?

    public init(
        id: UUID = UUID(),
        storyID: Int = 0,
        storyTitle: String,
        plainText: String,
        sourceDomain: String? = nil,
        artworkDirectory: URL? = nil
    ) {
        self.id = id
        self.storyID = storyID
        self.storyTitle = storyTitle
        self.plainText = plainText
        self.sourceDomain = sourceDomain
        self.artworkDirectory = artworkDirectory
    }

    public var estimatedMinutes: Int {
        let words = ArticleTextPreprocessor.paragraphsForSpeech(from: plainText)
            .reduce(0) { $0 + $1.split(whereSeparator: \.isWhitespace).count }
        return max(1, Int(round(Double(words) / 175.0)))
    }
}

/// 100% on-device offline audio reader using Apple's Enhanced/Premium/Personal voices
/// with non-blocking off-main-thread AVFoundation execution, reorderable queue,
/// saved reading position, speed presets, and Lock Screen artwork + time-synced controls.
@MainActor
@Observable
public final class AudioReaderController {
    public static let speedPresets: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5]

    public internal(set) var isPlayerVisible = false
    public internal(set) var isPlaying = false
    public internal(set) var isPreparingPlayback = false
    public internal(set) var currentStoryID: Int?
    public internal(set) var currentStoryTitle: String?
    public internal(set) var currentSourceDomain: String?
    public internal(set) var currentParagraphIndex = 0
    public internal(set) var totalParagraphs = 0
    public internal(set) var currentParagraphText: String = ""
    public internal(set) var spokenRange: NSRange?
    public internal(set) var queue: [AudioQueueItem] = []

    public var playbackSpeedMultiplier: Float = 1.0 {
        didSet {
            playbackRate = Self.utteranceRate(forSpeedMultiplier: playbackSpeedMultiplier)
        }
    }
    public var playbackRate: Float = AVSpeechUtteranceDefaultSpeechRate
    public var selectedVoiceIdentifier: String?

    @ObservationIgnored internal let engine = SpeechAudioEngine()
    @ObservationIgnored internal var activeToken: UUID?
    @ObservationIgnored internal var activeUtteranceBaseOffset: Int = 0
    @ObservationIgnored internal var resumeCharacterOffset: Int = 0
    @ObservationIgnored internal var paragraphs: [String] = []
    @ObservationIgnored internal var paragraphDurations: [TimeInterval] = []
    @ObservationIgnored internal var currentArtwork: MPMediaItemArtwork?
    @ObservationIgnored internal var artworkTask: Task<Void, Never>?
    @ObservationIgnored internal var savedPositions: [Int: Int] = [:]
    @ObservationIgnored internal let savedPositionsKey = "threadbare.audio.savedParagraphPositions.v1"

    public init() {
        engine.onDidStart = { [weak self] token in
            Task { @MainActor in self?.handleDidStart(token: token) }
        }
        engine.onWillSpeakRange = { [weak self] token, range in
            Task { @MainActor in self?.handleWillSpeakRange(token: token, range: range) }
        }
        engine.onDidFinish = { [weak self] token in
            Task { @MainActor in self?.handleDidFinish(token: token) }
        }
        loadSavedPositions()
        configureRemoteCommands()
    }

    /// Maps human-readable playback multipliers (0.75x–2.5x) onto AVSpeechUtterance's rate range.
    nonisolated public static func utteranceRate(forSpeedMultiplier multiplier: Float) -> Float {
        let clamped = min(max(multiplier, 0.5), 2.5)
        let scaled = AVSpeechUtteranceDefaultSpeechRate * (0.55 + 0.45 * clamped)
        return min(max(scaled, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
    }

    /// Loads available English voices off the main thread so VoicePickerSheet never stalls the UI.
    public static func loadAvailableVoices(languagePrefix: String = "en") async -> [AVSpeechSynthesisVoice] {
        await Task.detached(priority: .userInitiated) {
            AVSpeechSynthesisVoice.speechVoices()
                .filter { $0.language.hasPrefix(languagePrefix) }
                .sorted { $0.quality.rawValue > $1.quality.rawValue }
        }.value
    }

    /// Opens the audio player bar for a story without autoplaying, restoring any saved position.
    public func open(
        storyID: Int,
        storyTitle: String,
        plainText: String,
        sourceDomain: String? = nil,
        artworkDirectory: URL? = nil
    ) {
        if currentStoryID == storyID && !paragraphs.isEmpty {
            isPlayerVisible = true
            return
        }
        let item = AudioQueueItem(
            storyID: storyID,
            storyTitle: storyTitle,
            plainText: plainText,
            sourceDomain: sourceDomain,
            artworkDirectory: artworkDirectory
        )
        loadItem(item, autoplay: false)
        isPlayerVisible = true
    }

    /// Opens the player bar for a story (or closes it if the same story is already open).
    public func openOrToggle(
        storyID: Int,
        storyTitle: String,
        plainText: String,
        sourceDomain: String? = nil,
        artworkDirectory: URL? = nil
    ) {
        if isPlayerVisible, currentStoryID == storyID {
            dismissPlayer()
            return
        }
        open(storyID: storyID, storyTitle: storyTitle, plainText: plainText, sourceDomain: sourceDomain, artworkDirectory: artworkDirectory)
    }

    public func enqueue(
        storyID: Int = 0,
        storyTitle: String,
        plainText: String,
        sourceDomain: String? = nil,
        artworkDirectory: URL? = nil
    ) {
        let item = AudioQueueItem(
            storyID: storyID,
            storyTitle: storyTitle,
            plainText: plainText,
            sourceDomain: sourceDomain,
            artworkDirectory: artworkDirectory
        )
        if currentStoryTitle == nil {
            loadItem(item, autoplay: false)
            isPlayerVisible = true
        } else {
            queue.append(item)
            if !isPlayerVisible { isPlayerVisible = true }
        }
    }

    /// Smoothly dismisses the player bar while saving the current reading position and queue.
    public func dismissPlayer() {
        saveCurrentPosition()
        stopCurrentUtteranceOnly(deactivateSession: true)
        isPlayerVisible = false
        clearNowPlayingInfo()
    }

    public func stop() {
        dismissPlayer()
        artworkTask?.cancel()
        artworkTask = nil
        currentArtwork = nil
        currentStoryID = nil
        currentStoryTitle = nil
        currentSourceDomain = nil
        paragraphs = []
        paragraphDurations = []
        currentParagraphIndex = 0
        totalParagraphs = 0
        currentParagraphText = ""
        spokenRange = nil
        resumeCharacterOffset = 0
        queue.removeAll()
    }

    internal func loadItem(_ item: AudioQueueItem, autoplay: Bool) {
        saveCurrentPosition()
        stopCurrentUtteranceOnly(deactivateSession: false)

        let parsed = [item.storyTitle] + ArticleTextPreprocessor.paragraphsForSpeech(from: item.plainText)
        currentStoryID = item.storyID
        currentStoryTitle = item.storyTitle
        currentSourceDomain = item.sourceDomain
        paragraphs = parsed
        paragraphDurations = Self.estimateParagraphDurations(for: parsed)
        totalParagraphs = parsed.count

        let restored = (item.storyID != 0 ? savedPositions[item.storyID] : nil) ?? 0
        currentParagraphIndex = min(max(0, restored), max(0, parsed.count - 1))
        currentParagraphText = parsed.indices.contains(currentParagraphIndex) ? parsed[currentParagraphIndex] : ""
        spokenRange = nil
        resumeCharacterOffset = 0
        refreshLockScreenArtwork(storyID: item.storyID, directory: item.artworkDirectory, domain: item.sourceDomain)

        if autoplay {
            speakCurrentParagraph(fromUTF16Offset: 0, showPreparingIndicator: true)
        }
    }

    internal func stopCurrentUtteranceOnly(deactivateSession: Bool = false) {
        activeToken = nil
        isPlaying = false
        isPreparingPlayback = false
        engine.stop(deactivateSession: deactivateSession)
    }

    internal func speakCurrentParagraph(fromUTF16Offset offset: Int = 0, showPreparingIndicator: Bool = false) {
        guard currentParagraphIndex < paragraphs.count else {
            playNextQueued()
            return
        }
        let fullText = paragraphs[currentParagraphIndex]
        currentParagraphText = fullText
        saveCurrentPosition()

        let (sliceText, effectiveOffset) = sliceParagraph(fullText, fromUTF16Offset: offset)
        activeUtteranceBaseOffset = effectiveOffset
        resumeCharacterOffset = effectiveOffset
        spokenRange = NSRange(location: effectiveOffset, length: 0)

        let token = UUID()
        activeToken = token
        isPlaying = true
        isPreparingPlayback = showPreparingIndicator
        engine.speak(text: sliceText, rate: playbackRate, voiceIdentifier: selectedVoiceIdentifier, token: token)
        updateNowPlayingInfo()
    }

    private func sliceParagraph(_ fullText: String, fromUTF16Offset offset: Int) -> (String, Int) {
        let clampedOffset = min(max(0, offset), fullText.utf16.count)
        guard clampedOffset > 0,
              clampedOffset < fullText.utf16.count,
              let utf16Index = fullText.utf16.index(fullText.utf16.startIndex, offsetBy: clampedOffset, limitedBy: fullText.utf16.endIndex),
              let strIndex = utf16Index.samePosition(in: fullText) else {
            return (fullText, 0)
        }
        let remainder = String(fullText[strIndex...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return remainder.isEmpty ? (fullText, 0) : (remainder, clampedOffset)
    }
}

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
    }

    func removeQueueItems(atOffsets offsets: IndexSet) {
        for idx in offsets.sorted(by: >) where queue.indices.contains(idx) {
            queue.remove(at: idx)
        }
    }

    func removeQueueItem(id: UUID) {
        queue.removeAll { $0.id == id }
    }

    func clearQueue() {
        queue.removeAll()
    }

    func selectQueuedItem(id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let item = queue.remove(at: index)
        loadItem(item, autoplay: isPlaying)
    }

    func setPlaybackSpeed(_ multiplier: Float) {
        playbackSpeedMultiplier = multiplier
        if isPlaying {
            speakCurrentParagraph(fromUTF16Offset: resumeCharacterOffset, showPreparingIndicator: true)
        } else if currentStoryTitle != nil {
            updateNowPlayingInfo()
        }
    }

    func selectVoice(_ identifier: String?) {
        selectedVoiceIdentifier = identifier
        if isPlaying {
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
        guard currentStoryTitle != nil, !paragraphs.isEmpty else { return }
        speakCurrentParagraph(fromUTF16Offset: resumeCharacterOffset, showPreparingIndicator: true)
    }

    func pause() {
        guard isPlaying || isPreparingPlayback else { return }
        if let range = spokenRange {
            resumeCharacterOffset = range.location
        }
        stopCurrentUtteranceOnly(deactivateSession: false)
        saveCurrentPosition()
        updateNowPlayingInfo()
    }

    func togglePlayPause() {
        if isPlaying || isPreparingPlayback {
            pause()
        } else {
            resume()
        }
    }

    func skipForwardParagraph() {
        guard currentParagraphIndex + 1 < paragraphs.count else {
            playNextQueued()
            return
        }
        let wasPlaying = isPlaying
        stopCurrentUtteranceOnly(deactivateSession: false)
        currentParagraphIndex += 1
        currentParagraphText = paragraphs[currentParagraphIndex]
        spokenRange = nil
        resumeCharacterOffset = 0
        saveCurrentPosition()
        if wasPlaying {
            speakCurrentParagraph(fromUTF16Offset: 0, showPreparingIndicator: false)
        } else {
            updateNowPlayingInfo()
        }
    }

    func skipBackwardParagraph() {
        guard currentParagraphIndex > 0 else { return }
        let wasPlaying = isPlaying
        stopCurrentUtteranceOnly(deactivateSession: false)
        currentParagraphIndex -= 1
        currentParagraphText = paragraphs[currentParagraphIndex]
        spokenRange = nil
        resumeCharacterOffset = 0
        saveCurrentPosition()
        if wasPlaying {
            speakCurrentParagraph(fromUTF16Offset: 0, showPreparingIndicator: false)
        } else {
            updateNowPlayingInfo()
        }
    }

    func playNextQueued() {
        guard !queue.isEmpty else {
            if let storyID = currentStoryID {
                savedPositions.removeValue(forKey: storyID)
                persistSavedPositions()
            }
            stopCurrentUtteranceOnly(deactivateSession: false)
            resumeCharacterOffset = 0
            updateNowPlayingInfo()
            return
        }
        let next = queue.removeFirst()
        loadItem(next, autoplay: true)
    }
}
