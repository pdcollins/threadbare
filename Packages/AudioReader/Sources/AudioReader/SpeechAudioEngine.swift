import AVFAudio
import Foundation
import MediaPlayer
import os
import UIKit

/// Executes all blocking AVFoundation / MobileAsset / XPC audio calls on a dedicated
/// background serial queue so `@MainActor` and the UI thread NEVER hang or trigger
/// Xcode's "called on the main thread while audio session is active" runtime warning.
internal final class SpeechAudioEngine: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    var onDidStart: (@Sendable (UUID) -> Void)?
    var onWillSpeakRange: (@Sendable (UUID, NSRange) -> Void)?
    var onDidFinish: (@Sendable (UUID) -> Void)?

    private let queue = DispatchQueue(label: "com.threadbare.audio.engine", qos: .userInitiated)
    private let latestTokenLock = OSAllocatedUnfairLock<UUID?>(initialState: nil)

    // Accessed exclusively on `queue`
    private var synthesizer: AVSpeechSynthesizer?
    private var silentKeepAlivePlayer: AVAudioPlayer?
    private var isSessionConfigured = false
    private var isSessionActive = false
    private var activeUtteranceID: ObjectIdentifier?
    private var activeToken: UUID?
    private var cachedDefaultVoiceID: String?
    private var cachedSilentWAVData: Data?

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
            activeUtteranceID = nil
            activeToken = nil
            synth.stopSpeaking(at: .immediate)
        }

        guard latestTokenLock.withLock({ $0 == token }) else { return }

        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = rate
        utterance.voice = resolveVoiceOnQueue(identifier: voiceIdentifier)

        activeUtteranceID = ObjectIdentifier(utterance)
        activeToken = token
        synth.speak(utterance)
    }

    private func performStopOnQueue(deactivateSession: Bool) {
        activeUtteranceID = nil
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
        let utteranceID = ObjectIdentifier(utterance)
        queue.async { [weak self] in
            guard let self, utteranceID == self.activeUtteranceID, let token = self.activeToken else { return }
            self.onDidStart?(token)
        }
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        let utteranceID = ObjectIdentifier(utterance)
        queue.async { [weak self] in
            guard let self, utteranceID == self.activeUtteranceID, let token = self.activeToken else { return }
            self.onWillSpeakRange?(token, characterRange)
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let utteranceID = ObjectIdentifier(utterance)
        queue.async { [weak self] in
            guard let self, utteranceID == self.activeUtteranceID, let token = self.activeToken else { return }
            self.activeUtteranceID = nil
            self.activeToken = nil
            self.onDidFinish?(token)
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

/// Builds crisp 512x512 Lock Screen `MPMediaItemArtwork` off the main thread:
/// 1. Cached hero image from the archived article's local `media/` folder (if present & large enough)
/// 2. Bundle App Icon (once added to Assets)
/// 3. Branded editorial Threadbare tile with subtle domain monogram & waveform
internal enum LockScreenArtworkBuilder {
    static func buildArtworkBundle(artworkDirectory: URL?, sourceDomain: String?) -> (image: UIImage, artwork: MPMediaItemArtwork) {
        let image = loadArticleHeroImage(from: artworkDirectory)
            ?? loadBundleAppIcon()
            ?? renderEditorialFallbackImage(domain: sourceDomain)
        let size = image.size
        let artwork = MPMediaItemArtwork(boundsSize: size) { _ in image }
        return (image, artwork)
    }

    private static func loadArticleHeroImage(from directory: URL?) -> UIImage? {
        guard let directory else { return nil }
        let rasterExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "heic", "heif"]
        let searchDirectories = [
            directory,
            directory.appendingPathComponent("media", isDirectory: true)
        ]

        for dir in searchDirectories {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            let candidates = files
                .filter { rasterExtensions.contains($0.pathExtension.lowercased()) }
                .sorted { lhs, rhs in
                    let leftIsHero = lhs.deletingPathExtension().lastPathComponent.lowercased().hasPrefix("hero")
                    let rightIsHero = rhs.deletingPathExtension().lastPathComponent.lowercased().hasPrefix("hero")
                    if leftIsHero != rightIsHero { return leftIsHero }
                    return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
                }

            for fileURL in candidates.prefix(12) {
                guard let data = try? Data(contentsOf: fileURL),
                      let image = UIImage(data: data),
                      image.size.width >= 120, image.size.height >= 100 else { continue }
                return squareCropped(image, targetDimension: 512)
            }
        }
        return nil
    }

    private static func loadBundleAppIcon() -> UIImage? {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String],
              let iconName = files.last,
              let image = UIImage(named: iconName) else {
            return nil
        }
        return squareCropped(image, targetDimension: 512)
    }

    private static func squareCropped(_ image: UIImage, targetDimension: CGFloat) -> UIImage {
        let targetSize = CGSize(width: targetDimension, height: targetDimension)
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        return renderer.image { _ in
            let scale = max(targetDimension / max(1, image.size.width), targetDimension / max(1, image.size.height))
            let drawWidth = image.size.width * scale
            let drawHeight = image.size.height * scale
            let origin = CGPoint(x: (targetDimension - drawWidth) / 2, y: (targetDimension - drawHeight) / 2)
            image.draw(in: CGRect(origin: origin, size: CGSize(width: drawWidth, height: drawHeight)))
        }
    }

    private static func renderEditorialFallbackImage(domain: String?) -> UIImage {
        let size = CGSize(width: 512, height: 512)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let cgCtx = ctx.cgContext
            let colors = [
                UIColor(red: 0.14, green: 0.15, blue: 0.18, alpha: 1).cgColor,
                UIColor(red: 0.06, green: 0.06, blue: 0.08, alpha: 1).cgColor
            ]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                cgCtx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 512, y: 512), options: [])
            }

            let config = UIImage.SymbolConfiguration(pointSize: 150, weight: .semibold)
            if let symbol = UIImage(systemName: "waveform", withConfiguration: config)?
                .withTintColor(.systemOrange, renderingMode: .alwaysOriginal) {
                let symSize = symbol.size
                let origin = CGPoint(x: (512 - symSize.width) / 2, y: (512 - symSize.height) / 2 - 26)
                symbol.draw(at: origin)
            }

            let labelText = (domain?.isEmpty == false ? domain! : "Threadbare Reader").uppercased()
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.alignment = .center
            paragraphStyle.lineBreakMode = .byTruncatingTail
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 28, weight: .bold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.78),
                .paragraphStyle: paragraphStyle
            ]
            NSString(string: labelText).draw(in: CGRect(x: 36, y: 390, width: 440, height: 48), withAttributes: attrs)
        }
    }
}
