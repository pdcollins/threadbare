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
public final class AudioReaderController {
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

    @ObservationIgnored internal let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored internal var delegateProxy: SpeechDelegateProxy?
    @ObservationIgnored internal var silentKeepAlivePlayer: AVAudioPlayer?
    @ObservationIgnored internal var activeUtterance: AVSpeechUtterance?
    @ObservationIgnored internal var activeUtteranceBaseOffset: Int = 0
    @ObservationIgnored internal var resumeCharacterOffset: Int = 0
    @ObservationIgnored internal var paragraphs: [String] = []
    @ObservationIgnored internal var paragraphDurations: [TimeInterval] = []
    @ObservationIgnored internal var savedPositions: [Int: Int] = [:]
    @ObservationIgnored internal let savedPositionsKey = "threadbare.audio.savedParagraphPositions.v1"

    public init() {
        let proxy = SpeechDelegateProxy()
        self.delegateProxy = proxy
        proxy.onWillSpeakRange = { [weak self] utterance, range in
            Task { @MainActor in
                self?.handleWillSpeakRange(utterance: utterance, range: range)
            }
        }
        proxy.onDidFinish = { [weak self] utterance in
            Task { @MainActor in
                self?.handleDidFinish(utterance: utterance)
            }
        }
        synthesizer.delegate = proxy
        synthesizer.usesApplicationAudioSession = true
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

    /// Opens and begins speaking immediately.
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
        clearNowPlayingInfo()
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
        resumeCharacterOffset = 0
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
        resumeCharacterOffset = 0

        if autoplay {
            speakCurrentParagraph(fromUTF16Offset: 0)
        }
    }

    internal func stopCurrentUtteranceOnly() {
        activeUtterance = nil
        isPlaying = false
        synthesizer.stopSpeaking(at: .immediate)
        stopSilentKeepAlive()
    }

    internal func speakCurrentParagraph(fromUTF16Offset offset: Int = 0) {
        guard currentParagraphIndex < paragraphs.count else {
            playNextQueued()
            return
        }
        configureAudioSession()
        startSilentKeepAlive()

        let fullText = paragraphs[currentParagraphIndex]
        currentParagraphText = fullText
        saveCurrentPosition()

        let clampedOffset = min(max(0, offset), fullText.utf16.count)
        let sliceText: String
        let effectiveOffset: Int
        if clampedOffset > 0,
           clampedOffset < fullText.utf16.count,
           let utf16Index = fullText.utf16.index(fullText.utf16.startIndex, offsetBy: clampedOffset, limitedBy: fullText.utf16.endIndex),
           let strIndex = utf16Index.samePosition(in: fullText) {
            let remainder = String(fullText[strIndex...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if remainder.isEmpty {
                sliceText = fullText
                effectiveOffset = 0
            } else {
                sliceText = remainder
                effectiveOffset = clampedOffset
            }
        } else {
            sliceText = fullText
            effectiveOffset = 0
        }

        activeUtteranceBaseOffset = effectiveOffset
        resumeCharacterOffset = effectiveOffset
        spokenRange = NSRange(location: effectiveOffset, length: 0)

        let utterance = AVSpeechUtterance(string: sliceText)
        utterance.rate = playbackRate
        if let id = selectedVoiceIdentifier, let voice = AVSpeechSynthesisVoice(identifier: id) {
            utterance.voice = voice
        } else {
            utterance.voice = Self.availableVoices().first
        }

        // Clear any prior utterance before queuing the new one so stale callbacks are ignored.
        activeUtterance = utterance
        isPlaying = true
        synthesizer.stopSpeaking(at: .immediate)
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
            speakCurrentParagraph(fromUTF16Offset: resumeCharacterOffset)
        } else if currentStoryTitle != nil {
            updateNowPlayingInfo()
        }
    }

    func selectVoice(_ identifier: String?) {
        selectedVoiceIdentifier = identifier
        if isPlaying {
            speakCurrentParagraph(fromUTF16Offset: resumeCharacterOffset)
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
        speakCurrentParagraph(fromUTF16Offset: resumeCharacterOffset)
    }

    /// Uses deterministic stop + saved character offset instead of AVSpeechSynthesizer.pauseSpeaking(at:),
    /// which silently fails on certain iOS Enhanced/Premium neural voices.
    func pause() {
        guard isPlaying || synthesizer.isSpeaking else { return }
        if let range = spokenRange {
            resumeCharacterOffset = range.location
        }
        stopCurrentUtteranceOnly()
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
        stopCurrentUtteranceOnly()
        currentParagraphIndex += 1
        currentParagraphText = paragraphs[currentParagraphIndex]
        spokenRange = nil
        resumeCharacterOffset = 0
        saveCurrentPosition()
        if wasPlaying {
            speakCurrentParagraph(fromUTF16Offset: 0)
        } else {
            updateNowPlayingInfo()
        }
    }

    func skipBackwardParagraph() {
        guard currentParagraphIndex > 0 else { return }
        let wasPlaying = isPlaying
        stopCurrentUtteranceOnly()
        currentParagraphIndex -= 1
        currentParagraphText = paragraphs[currentParagraphIndex]
        spokenRange = nil
        resumeCharacterOffset = 0
        saveCurrentPosition()
        if wasPlaying {
            speakCurrentParagraph(fromUTF16Offset: 0)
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
            resumeCharacterOffset = 0
            updateNowPlayingInfo()
            return
        }
        let next = queue.removeFirst()
        loadStory(storyID: next.storyID, storyTitle: next.storyTitle, plainText: next.plainText, autoplay: true)
    }
}

internal extension AudioReaderController {
    func handleWillSpeakRange(utterance: AVSpeechUtterance, range: NSRange) {
        guard utterance === activeUtterance else { return }
        let absoluteLocation = activeUtteranceBaseOffset + range.location
        spokenRange = NSRange(location: absoluteLocation, length: range.length)
        resumeCharacterOffset = absoluteLocation
    }

    func handleDidFinish(utterance: AVSpeechUtterance) {
        guard utterance === activeUtterance, isPlaying else { return }
        activeUtterance = nil
        resumeCharacterOffset = 0
        if currentParagraphIndex + 1 < paragraphs.count {
            currentParagraphIndex += 1
            speakCurrentParagraph(fromUTF16Offset: 0)
        } else if !queue.isEmpty {
            playNextQueued()
        } else {
            if let storyID = currentStoryID {
                savedPositions.removeValue(forKey: storyID)
                persistSavedPositions()
            }
            isPlaying = false
            stopSilentKeepAlive()
            updateNowPlayingInfo()
        }
    }
}
