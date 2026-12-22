import AVFAudio
import Foundation
import HNCore
import MediaPlayer
import Observation

/// 100% on-device offline audio reader using Apple's Enhanced/Premium/Personal voices
/// with background audio playback and Lock Screen / AirPods controls.
@MainActor
@Observable
public final class AudioReaderController: NSObject, AVSpeechSynthesizerDelegate {
    public private(set) var isPlaying = false
    public private(set) var currentStoryTitle: String?
    public private(set) var currentParagraphIndex = 0
    public private(set) var totalParagraphs = 0
    public var playbackRate: Float = AVSpeechUtteranceDefaultSpeechRate
    public var selectedVoiceIdentifier: String?

    private let synthesizer = AVSpeechSynthesizer()
    private var paragraphs: [String] = []

    public override init() {
        super.init()
        synthesizer.delegate = self
        configureRemoteCommands()
    }

    /// Returns Apple's downloaded Premium & Enhanced voices first, falling back to default voices.
    public static func availableVoices(languagePrefix: String = "en") -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(languagePrefix) }
            .sorted { $0.quality.rawValue > $1.quality.rawValue }
    }

    public func play(storyTitle: String, plainText: String) {
        stop()
        configureAudioSession()

        self.currentStoryTitle = storyTitle
        self.paragraphs = [storyTitle] + ArticleTextPreprocessor.paragraphsForSpeech(from: plainText)
        self.totalParagraphs = paragraphs.count
        self.currentParagraphIndex = 0
        speakCurrentParagraph()
    }

    public func togglePlayPause() {
        if synthesizer.isPaused {
            synthesizer.continueSpeaking()
            isPlaying = true
        } else if synthesizer.isSpeaking {
            synthesizer.pauseSpeaking(at: .word)
            isPlaying = false
        }
        updateNowPlayingInfo()
    }

    public func skipForwardParagraph() {
        guard currentParagraphIndex + 1 < paragraphs.count else { return }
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

    public func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        isPlaying = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func speakCurrentParagraph() {
        guard currentParagraphIndex < paragraphs.count else {
            isPlaying = false
            return
        }
        let utterance = AVSpeechUtterance(string: paragraphs[currentParagraphIndex])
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
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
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
    }

    private func updateNowPlayingInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: currentStoryTitle ?? "Hacker News Article",
            MPMediaItemPropertyArtist: "OfflineHN Audio Reader",
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.isPlaying else { return }
            if self.currentParagraphIndex + 1 < self.paragraphs.count {
                self.currentParagraphIndex += 1
                self.speakCurrentParagraph()
            } else {
                self.isPlaying = false
                self.updateNowPlayingInfo()
            }
        }
    }
}
