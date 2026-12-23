import AVFAudio
import Foundation
import HNCore
import MediaPlayer
import Observation

public struct AudioQueueItem: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let storyTitle: String
    public let plainText: String

    public init(id: UUID = UUID(), storyTitle: String, plainText: String) {
        self.id = id
        self.storyTitle = storyTitle
        self.plainText = plainText
    }
}

/// 100% on-device offline audio reader using Apple's Enhanced/Premium/Personal voices
/// with background audio playback, commute queueing, speed presets, and Lock Screen / AirPods controls.
@MainActor
@Observable
public final class AudioReaderController: NSObject, AVSpeechSynthesizerDelegate {
    public static let speedPresets: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5]

    public private(set) var isPlaying = false
    public private(set) var currentStoryTitle: String?
    public private(set) var currentParagraphIndex = 0
    public private(set) var totalParagraphs = 0
    public private(set) var currentParagraphText: String = ""
    public private(set) var spokenRange: NSRange?
    public private(set) var queue: [AudioQueueItem] = []

    public var playbackSpeedMultiplier: Float = 1.0 {
        didSet {
            playbackRate = Self.utteranceRate(forSpeedMultiplier: playbackSpeedMultiplier)
        }
    }
    public var playbackRate: Float = AVSpeechUtteranceDefaultSpeechRate
    public var selectedVoiceIdentifier: String?

    private let synthesizer = AVSpeechSynthesizer()
    private var paragraphs: [String] = []

    public override init() {
        super.init()
        synthesizer.delegate = self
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

    public func play(storyTitle: String, plainText: String) {
        stopCurrentUtteranceOnly()
        configureAudioSession()

        self.currentStoryTitle = storyTitle
        self.paragraphs = [storyTitle] + ArticleTextPreprocessor.paragraphsForSpeech(from: plainText)
        self.totalParagraphs = paragraphs.count
        self.currentParagraphIndex = 0
        self.spokenRange = nil
        speakCurrentParagraph()
    }

    public func enqueue(storyTitle: String, plainText: String) {
        if currentStoryTitle == nil {
            play(storyTitle: storyTitle, plainText: plainText)
        } else {
            queue.append(AudioQueueItem(storyTitle: storyTitle, plainText: plainText))
        }
    }

    public func setPlaybackSpeed(_ multiplier: Float) {
        playbackSpeedMultiplier = multiplier
        if isPlaying {
            synthesizer.stopSpeaking(at: .immediate)
            speakCurrentParagraph()
        }
    }

    public func selectVoice(_ identifier: String?) {
        selectedVoiceIdentifier = identifier
        if isPlaying {
            synthesizer.stopSpeaking(at: .immediate)
            speakCurrentParagraph()
        }
    }

    public func cyclePlaybackSpeed() {
        if let idx = Self.speedPresets.firstIndex(where: { abs($0 - playbackSpeedMultiplier) < 0.05 }) {
            let nextIndex = (idx + 1) % Self.speedPresets.count
            setPlaybackSpeed(Self.speedPresets[nextIndex])
        } else {
            setPlaybackSpeed(1.0)
        }
    }

    public func resume() {
        if synthesizer.isPaused {
            synthesizer.continueSpeaking()
            isPlaying = true
            updateNowPlayingInfo()
        } else if !synthesizer.isSpeaking, currentStoryTitle != nil {
            speakCurrentParagraph()
        }
    }

    public func pause() {
        guard synthesizer.isSpeaking, !synthesizer.isPaused else { return }
        synthesizer.pauseSpeaking(at: .word)
        isPlaying = false
        updateNowPlayingInfo()
    }

    public func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    public func skipForwardParagraph() {
        guard currentParagraphIndex + 1 < paragraphs.count else {
            playNextQueued()
            return
        }
        synthesizer.stopSpeaking(at: .immediate)
        currentParagraphIndex += 1
        speakCurrentParagraph()
    }

    public func skipBackwardParagraph() {
        guard currentParagraphIndex > 0 else { return }
        synthesizer.stopSpeaking(at: .immediate)
        currentParagraphIndex -= 1
        speakCurrentParagraph()
    }

    public func playNextQueued() {
        guard !queue.isEmpty else {
            stop()
            return
        }
        let next = queue.removeFirst()
        play(storyTitle: next.storyTitle, plainText: next.plainText)
    }

    public func stop() {
        stopCurrentUtteranceOnly()
        currentStoryTitle = nil
        paragraphs = []
        currentParagraphIndex = 0
        totalParagraphs = 0
        currentParagraphText = ""
        spokenRange = nil
        queue.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func stopCurrentUtteranceOnly() {
        isPlaying = false
        synthesizer.stopSpeaking(at: .immediate)
    }

    private func speakCurrentParagraph() {
        guard currentParagraphIndex < paragraphs.count else {
            playNextQueued()
            return
        }
        let text = paragraphs[currentParagraphIndex]
        currentParagraphText = text
        spokenRange = nil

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

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.allowBluetoothA2DP])
        try? session.setActive(true)
    }

    private func configureRemoteCommands() {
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
    }

    private func updateNowPlayingInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: currentStoryTitle ?? "Hacker News Article",
            MPMediaItemPropertyArtist: "Threadbare Reader",
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackSpeedMultiplier) : 0.0
        ]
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
                self.isPlaying = false
                self.updateNowPlayingInfo()
            }
        }
    }
}
