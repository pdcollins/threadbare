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

    public init(id: UUID = UUID(), storyID: Int = 0, storyTitle: String, plainText: String) {
        self.id = id
        self.storyID = storyID
        self.storyTitle = storyTitle
        self.plainText = plainText
    }

    public var estimatedMinutes: Int {
        let words = ArticleTextPreprocessor.paragraphsForSpeech(from: plainText)
            .reduce(0) { $0 + $1.split(whereSeparator: \.isWhitespace).count }
        return max(1, Int(round(Double(words) / 175.0)))
    }
}

/// 100% on-device offline audio reader using Apple's Enhanced/Premium/Personal voices
/// with background audio playback, reorderable queue, saved reading position,
/// speed presets, and Lock Screen / AirPods time-synced controls.
@MainActor
@Observable
public final class AudioReaderController: NSObject {
    public static let speedPresets: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5]

    public internal(set) var isPlayerVisible = false
    public internal(set) var isPlaying = false
    public internal(set) var currentStoryID: Int?
    public internal(set) var currentStoryTitle: String?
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

    internal let synthesizer = AVSpeechSynthesizer()
    internal var paragraphs: [String] = []
    internal var paragraphDurations: [TimeInterval] = []
    internal var savedPositions: [Int: Int] = [:]
    internal let savedPositionsKey = "threadbare.audio.savedParagraphPositions.v1"

    public override init() {
        super.init()
        synthesizer.delegate = self
        loadSavedPositions()
        configureRemoteCommands()
    }

    /// Maps human-readable playback multipliers (0.75x–2.5x) onto AVSpeechUtterance's rate range.
    nonisolated public static func utteranceRate(forSpeedMultiplier multiplier: Float) -> Float {
        let clamped = min(max(multiplier, 0.5), 2.5)
        let scaled = AVSpeechUtteranceDefaultSpeechRate * (0.55 + 0.45 * clamped)
        return min(max(scaled, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
    }

    /// Returns Apple's downloaded Premium & Enhanced voices first, falling back to default voices.
    public static func availableVoices(languagePrefix: String = "en") -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(languagePrefix) }
            .sorted { $0.quality.rawValue > $1.quality.rawValue }
    }

    /// Opens the audio player bar for a story without autoplaying, restoring any saved position.
    /// Tapping again while the same story is already open smoothly dismisses and saves place.
    public func openOrToggle(storyID: Int, storyTitle: String, plainText: String) {
        if isPlayerVisible, currentStoryID == storyID {
            dismissPlayer()
            return
        }
        loadStory(storyID: storyID, storyTitle: storyTitle, plainText: plainText, autoplay: false)
        isPlayerVisible = true
    }

    /// Opens and begins speaking immediately (e.g. when jumping from the queue while playing).
    public func play(storyID: Int = 0, storyTitle: String, plainText: String) {
        loadStory(storyID: storyID, storyTitle: storyTitle, plainText: plainText, autoplay: true)
        isPlayerVisible = true
    }

    public func enqueue(storyID: Int = 0, storyTitle: String, plainText: String) {
        if currentStoryTitle == nil {
            loadStory(storyID: storyID, storyTitle: storyTitle, plainText: plainText, autoplay: false)
            isPlayerVisible = true
        } else {
            queue.append(AudioQueueItem(storyID: storyID, storyTitle: storyTitle, plainText: plainText))
            if !isPlayerVisible {
                isPlayerVisible = true
            }
        }
    }

    /// Smoothly dismisses the player bar while saving the current reading position and queue.
    public func dismissPlayer() {
        saveCurrentPosition()
        stopCurrentUtteranceOnly()
        isPlayerVisible = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    public func stop() {
        dismissPlayer()
        currentStoryID = nil
        currentStoryTitle = nil
        paragraphs = []
        paragraphDurations = []
        currentParagraphIndex = 0
        totalParagraphs = 0
        currentParagraphText = ""
        spokenRange = nil
        queue.removeAll()
    }

    internal func loadStory(storyID: Int, storyTitle: String, plainText: String, autoplay: Bool) {
        saveCurrentPosition()
        stopCurrentUtteranceOnly()

        let parsed = [storyTitle] + ArticleTextPreprocessor.paragraphsForSpeech(from: plainText)
        currentStoryID = storyID
        currentStoryTitle = storyTitle
        paragraphs = parsed
        paragraphDurations = Self.estimateParagraphDurations(for: parsed)
        totalParagraphs = parsed.count

        let restored = (storyID != 0 ? savedPositions[storyID] : nil) ?? 0
        currentParagraphIndex = min(max(0, restored), max(0, parsed.count - 1))
        currentParagraphText = parsed.indices.contains(currentParagraphIndex) ? parsed[currentParagraphIndex] : ""
        spokenRange = nil

        if autoplay {
            configureAudioSession()
            speakCurrentParagraph()
        }
    }

    internal func stopCurrentUtteranceOnly() {
        isPlaying = false
        synthesizer.stopSpeaking(at: .immediate)
    }

    internal func speakCurrentParagraph() {
        guard currentParagraphIndex < paragraphs.count else {
            playNextQueued()
            return
        }
        let text = paragraphs[currentParagraphIndex]
        currentParagraphText = text
        spokenRange = nil
        saveCurrentPosition()

        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = playbackRate
        if let id = selectedVoiceIdentifier, let voice = AVSpeechSynthesisVoice(identifier: id) {
            utterance.voice = voice
        } else {
            utterance.voice = Self.availableVoices().first
        }
        isPlaying = true
        synthesizer.speak(utterance)
        updateNowPlayingInfo()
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
        let shouldAutoplay = isPlaying
        loadStory(
            storyID: item.storyID,
            storyTitle: item.storyTitle,
            plainText: item.plainText,
            autoplay: shouldAutoplay
        )
    }

    func setPlaybackSpeed(_ multiplier: Float) {
        playbackSpeedMultiplier = multiplier
        if isPlaying {
            synthesizer.stopSpeaking(at: .immediate)
            speakCurrentParagraph()
        } else {
            if synthesizer.isPaused || synthesizer.isSpeaking {
                synthesizer.stopSpeaking(at: .immediate)
            }
            if currentStoryTitle != nil {
                updateNowPlayingInfo()
            }
        }
    }

    func selectVoice(_ identifier: String?) {
        selectedVoiceIdentifier = identifier
        if isPlaying {
            synthesizer.stopSpeaking(at: .immediate)
            speakCurrentParagraph()
        } else if synthesizer.isPaused || synthesizer.isSpeaking {
            // Discard paused utterance created with the previous voice so Play uses the new voice immediately.
            synthesizer.stopSpeaking(at: .immediate)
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
        if synthesizer.isPaused {
            synthesizer.continueSpeaking()
            isPlaying = true
            updateNowPlayingInfo()
        } else if !synthesizer.isSpeaking, currentStoryTitle != nil {
            configureAudioSession()
            speakCurrentParagraph()
        }
    }

    func pause() {
        guard isPlaying else { return }
        if synthesizer.isSpeaking, !synthesizer.isPaused {
            synthesizer.pauseSpeaking(at: .word)
        }
        isPlaying = false
        saveCurrentPosition()
        updateNowPlayingInfo()
    }

    func togglePlayPause() {
        if isPlaying {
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
        synthesizer.stopSpeaking(at: .immediate)
        currentParagraphIndex += 1
        currentParagraphText = paragraphs[currentParagraphIndex]
        spokenRange = nil
        saveCurrentPosition()
        if wasPlaying {
            speakCurrentParagraph()
        } else {
            updateNowPlayingInfo()
        }
    }

    func skipBackwardParagraph() {
        guard currentParagraphIndex > 0 else { return }
        let wasPlaying = isPlaying
        synthesizer.stopSpeaking(at: .immediate)
        currentParagraphIndex -= 1
        currentParagraphText = paragraphs[currentParagraphIndex]
        spokenRange = nil
        saveCurrentPosition()
        if wasPlaying {
            speakCurrentParagraph()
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
            stopCurrentUtteranceOnly()
            updateNowPlayingInfo()
            return
        }
        let next = queue.removeFirst()
        loadStory(storyID: next.storyID, storyTitle: next.storyTitle, plainText: next.plainText, autoplay: true)
    }
}

extension AudioReaderController: AVSpeechSynthesizerDelegate {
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

    nonisolated public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        Task { @MainActor in
            self.spokenRange = characterRange
        }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.isPlaying else { return }
            if self.currentParagraphIndex + 1 < self.paragraphs.count {
                self.currentParagraphIndex += 1
                self.speakCurrentParagraph()
            } else if !self.queue.isEmpty {
                self.playNextQueued()
            } else {
                if let storyID = self.currentStoryID {
                    self.savedPositions.removeValue(forKey: storyID)
                    self.persistSavedPositions()
                }
                self.isPlaying = false
                self.updateNowPlayingInfo()
            }
        }
    }
}
