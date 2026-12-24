import AVFoundation
import Foundation
import os

private final class TaggedSpeechUtterance: AVSpeechUtterance {
    let token: UUID

    init(string: String, token: UUID) {
        self.token = token
        super.init(string: string)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("TaggedSpeechUtterance does not support NSCoding")
    }
}

/// Executes all blocking AVFoundation / MobileAsset / XPC audio calls on a dedicated
/// background serial queue so `@MainActor` and the UI thread NEVER hang or trigger
/// Xcode's "called on the main thread while audio session is active" runtime warning.
internal final class SpeechAudioEngine: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private struct Callbacks: Sendable {
        var onDidStart: (@Sendable (UUID) -> Void)?
        var onWillSpeakRange: (@Sendable (UUID, NSRange) -> Void)?
        var onDidFinish: (@Sendable (UUID) -> Void)?
        var onDidCancel: (@Sendable (UUID) -> Void)?
        var onAudioInterrupted: (@Sendable () -> Void)?
    }

    private let callbacksLock = OSAllocatedUnfairLock<Callbacks>(initialState: Callbacks())
    private let queue = DispatchQueue(label: "com.threadbare.audio.engine", qos: .userInitiated)
    private let latestTokenLock = OSAllocatedUnfairLock<UUID?>(initialState: nil)
    private var notificationObservers: [NSObjectProtocol] = []

    // Accessed exclusively on `queue`
    private var synthesizer: AVSpeechSynthesizer?
    private var silentKeepAlivePlayer: AVAudioPlayer?
    private var isSessionConfigured = false
    private var isSessionActive = false
    private var activeToken: UUID?
    private var cachedDefaultVoiceID: String?
    private var cachedSilentWAVData: Data?

    override init() {
        super.init()
        registerAudioSessionObservers()
    }

    deinit {
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func setCallbacks(
        onDidStart: @escaping @Sendable (UUID) -> Void,
        onWillSpeakRange: @escaping @Sendable (UUID, NSRange) -> Void,
        onDidFinish: @escaping @Sendable (UUID) -> Void,
        onDidCancel: @escaping @Sendable (UUID) -> Void,
        onAudioInterrupted: @escaping @Sendable () -> Void
    ) {
        callbacksLock.withLock { state in
            state.onDidStart = onDidStart
            state.onWillSpeakRange = onWillSpeakRange
            state.onDidFinish = onDidFinish
            state.onDidCancel = onDidCancel
            state.onAudioInterrupted = onAudioInterrupted
        }
    }

    private func registerAudioSessionObservers() {
        let center = NotificationCenter.default
        notificationObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: rawType) == .began else { return }
            self?.handleSystemAudioInterruption(resetSessionConfig: false)
        })
        notificationObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: rawReason) == .oldDeviceUnavailable else { return }
            self?.handleSystemAudioInterruption(resetSessionConfig: false)
        })
        notificationObservers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] _ in
            self?.handleSystemAudioInterruption(resetSessionConfig: true)
        })
    }

    private func handleSystemAudioInterruption(resetSessionConfig: Bool) {
        latestTokenLock.withLock { $0 = nil }
        queue.async { [weak self] in
            guard let self else { return }
            self.activeToken = nil
            if resetSessionConfig {
                self.synthesizer?.delegate = nil
                self.synthesizer = nil
                self.isSessionConfigured = false
            } else if let synth = self.synthesizer, synth.isSpeaking || synth.isPaused {
                synth.stopSpeaking(at: .immediate)
            }
            self.silentKeepAlivePlayer?.stop()
            self.silentKeepAlivePlayer = nil
            self.isSessionActive = false
            let handler = self.callbacksLock.withLock { $0.onAudioInterrupted }
            handler?()
        }
    }

    /// Pre-warms `AVSpeechSynthesizer`, voice assets, and the silent keep-alive buffer
    /// completely off the main thread so the first audio menu open & Play tap are instant.
    func warmUp() {
        queue.async { [weak self] in
            guard let self else { return }
            _ = self.ensureSynthesizer()
            _ = self.resolveVoiceOnQueue(identifier: nil)
            if self.cachedSilentWAVData == nil {
                self.cachedSilentWAVData = Self.makeSilentWAVData(durationSeconds: 1.0, sampleRate: 8_000)
            }
        }
    }

    func speak(text: String, rate: Float, voiceIdentifier: String?, token: UUID) {
        latestTokenLock.withLock { $0 = token }
        queue.async { [weak self] in
            self?.performSpeakOnQueue(text: text, rate: rate, voiceIdentifier: voiceIdentifier, token: token)
        }
    }

    func stop(deactivateSession: Bool = false) {
        latestTokenLock.withLock { $0 = nil }
        queue.async { [weak self] in
            self?.performStopOnQueue(deactivateSession: deactivateSession)
        }
    }

    private func ensureSynthesizer() -> AVSpeechSynthesizer {
        if let existing = synthesizer { return existing }
        let synth = AVSpeechSynthesizer()
        synth.delegate = self
        synth.usesApplicationAudioSession = true
        synthesizer = synth
        return synth
    }

    private func configureAndActivateSessionIfNeeded() {
        let session = AVAudioSession.sharedInstance()
        if !isSessionConfigured {
            // Note: `.allowBluetoothA2DP` is invalid for `.playback` and throws OSStatus -50;
            // `.playback` automatically routes to Bluetooth A2DP & AirPlay without extra options.
            try? session.setCategory(.playback, mode: .spokenAudio, options: [])
            // 23ms spoken-audio IO buffer prevents audio stutter when UIKit cold-compiles
            // first-time context menu glass shaders or connects to CoreHaptics.
            try? session.setPreferredIOBufferDuration(0.023)
            isSessionConfigured = true
        }
        if !isSessionActive {
            try? session.setActive(true)
            isSessionActive = true
        }
    }

    private func startSilentKeepAliveOnQueue() {
        if let existing = silentKeepAlivePlayer {
            if !existing.isPlaying { existing.play() }
            return
        }
        let wavData = cachedSilentWAVData ?? Self.makeSilentWAVData(durationSeconds: 1.0, sampleRate: 8_000)
        cachedSilentWAVData = wavData
        guard let player = try? AVAudioPlayer(data: wavData, fileTypeHint: AVFileType.wav.rawValue) else { return }
        player.numberOfLoops = -1
        player.volume = 0.0
        player.prepareToPlay()
        player.play()
        silentKeepAlivePlayer = player
    }

    private func resolveVoiceOnQueue(identifier: String?) -> AVSpeechSynthesisVoice? {
        if let identifier, let explicit = AVSpeechSynthesisVoice(identifier: identifier) {
            return explicit
        }
        if let cachedID = cachedDefaultVoiceID, let cached = AVSpeechSynthesisVoice(identifier: cachedID) {
            return cached
        }
        let best = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("en") }
            .sorted { $0.quality.rawValue > $1.quality.rawValue }
            .first
        cachedDefaultVoiceID = best?.identifier
        return best
    }

    private func performSpeakOnQueue(text: String, rate: Float, voiceIdentifier: String?, token: UUID) {
        guard latestTokenLock.withLock({ $0 == token }) else { return }
        configureAndActivateSessionIfNeeded()
        startSilentKeepAliveOnQueue()

        let synth = ensureSynthesizer()
        if synth.isSpeaking || synth.isPaused {
            activeToken = nil
            synth.stopSpeaking(at: .immediate)
        }

        guard latestTokenLock.withLock({ $0 == token }) else { return }

        let utterance = TaggedSpeechUtterance(string: text, token: token)
        utterance.rate = rate
        utterance.voice = resolveVoiceOnQueue(identifier: voiceIdentifier)

        activeToken = token
        synth.speak(utterance)
    }

    private func performStopOnQueue(deactivateSession: Bool) {
        activeToken = nil
        if let synth = synthesizer, synth.isSpeaking || synth.isPaused {
            synth.stopSpeaking(at: .immediate)
        }
        silentKeepAlivePlayer?.stop()
        silentKeepAlivePlayer = nil
        if deactivateSession && isSessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            isSessionActive = false
        }
    }

    // MARK: - AVSpeechSynthesizerDelegate

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        guard let token = (utterance as? TaggedSpeechUtterance)?.token else { return }
        queue.async { [weak self] in
            guard let self, token == self.activeToken else { return }
            let handler = self.callbacksLock.withLock { $0.onDidStart }
            handler?(token)
        }
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        guard let token = (utterance as? TaggedSpeechUtterance)?.token else { return }
        queue.async { [weak self] in
            guard let self, token == self.activeToken else { return }
            let handler = self.callbacksLock.withLock { $0.onWillSpeakRange }
            handler?(token, characterRange)
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        guard let token = (utterance as? TaggedSpeechUtterance)?.token else { return }
        queue.async { [weak self] in
            guard let self, token == self.activeToken else { return }
            self.activeToken = nil
            let handler = self.callbacksLock.withLock { $0.onDidFinish }
            handler?(token)
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        guard let token = (utterance as? TaggedSpeechUtterance)?.token else { return }
        queue.async { [weak self] in
            guard let self, token == self.activeToken else { return }
            self.activeToken = nil
            let handler = self.callbacksLock.withLock { $0.onDidCancel }
            handler?(token)
        }
    }

    private static func makeSilentWAVData(durationSeconds: Double, sampleRate: Int) -> Data {
        let numSamples = Int(durationSeconds * Double(sampleRate))
        let dataSize = UInt32(numSamples * 2)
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
        appendLE(UInt16(1))
        appendLE(UInt16(1))
        appendLE(UInt32(sampleRate))
        appendLE(UInt32(sampleRate * 2))
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
