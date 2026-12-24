import AVFAudio
import Foundation
import HNCore
import MediaPlayer
import Observation
import UIKit

public struct AudioQueueItem: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let storyID: Int
    public let storyTitle: String
    public var plainText: String
    public var segments: [SpokenSegment]?
    public let unitLabel: String
    public let sourceDomain: String?
    public var artworkDirectory: URL?
    public var isLoading: Bool
    public var loadingStatus: String?
    public var estimatedMinutes: Int

    public init(
        id: UUID = UUID(),
        storyID: Int = 0,
        storyTitle: String,
        plainText: String,
        segments: [SpokenSegment]? = nil,
        unitLabel: String = "Paragraph",
        sourceDomain: String? = nil,
        artworkDirectory: URL? = nil,
        isLoading: Bool = false,
        loadingStatus: String? = nil
    ) {
        self.id = id
        self.storyID = storyID
        self.storyTitle = storyTitle
        self.plainText = plainText
        self.segments = segments
        self.unitLabel = unitLabel
        self.sourceDomain = sourceDomain
        self.artworkDirectory = artworkDirectory
        self.isLoading = isLoading
        self.loadingStatus = loadingStatus
        self.estimatedMinutes = Self.fastEstimatedMinutes(plainText: plainText, segments: segments, isLoading: isLoading)
    }

    public static func fastEstimatedMinutes(plainText: String, segments: [SpokenSegment]?, isLoading: Bool) -> Int {
        guard !isLoading else { return 0 }
        let charCount: Int
        if let segments {
            charCount = segments.reduce(0) { $0 + $1.text.count }
        } else {
            charCount = plainText.count
        }
        // ~5.5 characters per word, ~175 words per minute -> ~960 chars/min (O(1) with zero regex work in UI).
        return max(1, Int(round(Double(charCount) / 960.0)))
    }
}

/// 100% on-device offline audio reader using Apple's Enhanced/Premium/Personal voices
/// with non-blocking off-main-thread AVFoundation execution, reorderable queue,
/// saved reading position, comment-chain playback, speed presets, and Lock Screen + in-app artwork.
@MainActor
@Observable
public final class AudioReaderController {
    public static let speedPresets: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5]

    public internal(set) var isPlayerVisible = false
    public internal(set) var isPlaying = false
    public internal(set) var isPreparingPlayback = false
    public internal(set) var preparingStatusText: String = "Preparing voice..."
    public internal(set) var currentStoryID: Int?
    public internal(set) var currentStoryTitle: String?
    public internal(set) var currentSourceDomain: String?
    public internal(set) var currentArtworkImage: UIImage?
    public internal(set) var currentUnitLabel: String = "Paragraph"
    public internal(set) var currentParagraphIndex = 0
    public internal(set) var totalParagraphs = 0
    public internal(set) var currentUnitNumber = 1
    public internal(set) var totalUnits = 1
    public internal(set) var currentParagraphText: String = ""
    public internal(set) var spokenRange: NSRange?
    public internal(set) var totalDurationSeconds: TimeInterval = 0
    public internal(set) var queue: [AudioQueueItem] = []
    public internal(set) var sleepTimerOption: SleepTimerOption = .off
    public internal(set) var sleepTimerRemainingSeconds: TimeInterval?
    public internal(set) var playbackNotice: String?

    public var hasLoadedContent: Bool {
        currentStoryTitle != nil || !queue.isEmpty
    }

    /// Original HN story ID for navigation (maps negative comment audio IDs back to positive story IDs).
    public var currentSourceStoryID: Int? {
        guard let id = currentStoryID, id != 0 else { return nil }
        return abs(id)
    }

    public var playbackSpeedMultiplier: Float = 1.0 {
        didSet {
            playbackRate = Self.utteranceRate(forSpeedMultiplier: playbackSpeedMultiplier)
            UserDefaults.standard.set(playbackSpeedMultiplier, forKey: savedSpeedKey)
        }
    }
    public var playbackRate: Float = AVSpeechUtteranceDefaultSpeechRate
    public var selectedVoiceIdentifier: String? {
        didSet {
            if let selectedVoiceIdentifier {
                UserDefaults.standard.set(selectedVoiceIdentifier, forKey: savedVoiceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: savedVoiceKey)
            }
        }
    }

    @ObservationIgnored internal let engine = SpeechAudioEngine()
    @ObservationIgnored internal var activeToken: UUID?
    @ObservationIgnored internal var activeLoadTask: Task<Void, Never>?
    @ObservationIgnored internal var activeUtteranceBaseOffset: Int = 0
    @ObservationIgnored internal var resumeCharacterOffset: Int = 0
    @ObservationIgnored internal var currentItem: AudioQueueItem?
    @ObservationIgnored internal var segments: [SpokenSegment] = []
    internal var paragraphDurations: [TimeInterval] = []
    @ObservationIgnored internal var currentArtwork: MPMediaItemArtwork?
    @ObservationIgnored internal var artworkTask: Task<Void, Never>?
    @ObservationIgnored internal var savedPositions: [Int: Int] = [:]
    @ObservationIgnored internal var didConfigureRemoteCommands = false
    @ObservationIgnored internal var sleepTimerTask: Task<Void, Never>?
    @ObservationIgnored internal var noticeDismissTask: Task<Void, Never>?
    @ObservationIgnored internal let savedPositionsKey = "threadbare.audio.savedParagraphPositions.v1"
    @ObservationIgnored internal let savedQueueKey = "threadbare.audio.persistedQueue.v1"
    @ObservationIgnored internal let savedActiveItemKey = "threadbare.audio.persistedActiveItem.v1"
    @ObservationIgnored internal let savedVoiceKey = "threadbare.audio.selectedVoiceIdentifier.v1"
    @ObservationIgnored internal let savedSpeedKey = "threadbare.audio.playbackSpeedMultiplier.v1"
    nonisolated private static let voiceLookupQueue = DispatchQueue(label: "com.threadbare.audio.voices", qos: .utility)

    public init() {
        let storedSpeed = UserDefaults.standard.float(forKey: savedSpeedKey)
        if storedSpeed >= 0.5 && storedSpeed <= 2.5 {
            self.playbackSpeedMultiplier = storedSpeed
            self.playbackRate = Self.utteranceRate(forSpeedMultiplier: storedSpeed)
        }
        self.selectedVoiceIdentifier = UserDefaults.standard.string(forKey: savedVoiceKey)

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
        restorePersistedSession()
    }

    /// Maps human-readable playback multipliers (0.75x–2.5x) onto AVSpeechUtterance's rate range.
    nonisolated public static func utteranceRate(forSpeedMultiplier multiplier: Float) -> Float {
        let clamped = min(max(multiplier, 0.5), 2.5)
        let scaled = AVSpeechUtteranceDefaultSpeechRate * (0.55 + 0.45 * clamped)
        return min(max(scaled, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
    }

    public internal(set) var availableVoicesCache: [AVSpeechSynthesisVoice] = []

    /// Pre-warms AVSpeechSynthesizer, default voice assets, silent keep-alive WAV, and voice picker list off main thread.
    public func warmUpInBackground() {
        configureRemoteCommandsIfNeeded()
        engine.warmUp()
        Task { [weak self] in
            let voices = await Self.loadAvailableVoices()
            self?.availableVoicesCache = voices
        }
    }

    /// Loads available English voices on a dedicated GCD queue (outside Swift's Cooperative Thread Pool)
    /// so `AVSpeechSynthesisVoice.speechVoices()` never triggers `unsafeForcedSync` or stalls the UI.
    nonisolated public static func loadAvailableVoices(languagePrefix: String = "en") async -> [AVSpeechSynthesisVoice] {
        await withCheckedContinuation { continuation in
            voiceLookupQueue.async {
                let voices = AVSpeechSynthesisVoice.speechVoices()
                    .filter { $0.language.hasPrefix(languagePrefix) }
                    .sorted { $0.quality.rawValue > $1.quality.rawValue }
                continuation.resume(returning: voices)
            }
        }
    }

    /// Minimizes or restores the playback bar in its exact current state (keeps audio playing if active,
    /// preserves queue and reading position if paused/closed).
    public func togglePlayerVisibility() {
        guard hasLoadedContent else { return }
        if !isPlayerVisible, currentStoryTitle == nil, let first = queue.first {
            queue.removeFirst()
            persistQueue()
            loadItem(first, autoplay: false, startFromBeginning: true)
        }
        isPlayerVisible.toggle()
    }

    public func dismissPlayer() {
        activeLoadTask?.cancel()
        saveCurrentPosition()
        persistActiveItem()
        stopCurrentUtteranceOnly(deactivateSession: true)
        isPlayerVisible = false
        clearNowPlayingInfo()
    }

    public func stop() {
        dismissPlayer()
        artworkTask?.cancel()
        artworkTask = nil
        currentArtwork = nil
        currentArtworkImage = nil
        currentItem = nil
        currentStoryID = nil
        currentStoryTitle = nil
        currentSourceDomain = nil
        segments = []
        paragraphDurations = []
        totalDurationSeconds = 0
        currentParagraphIndex = 0
        totalParagraphs = 0
        currentUnitNumber = 1
        totalUnits = 1
        currentParagraphText = ""
        spokenRange = nil
        resumeCharacterOffset = 0
        queue.removeAll()
        persistActiveItem()
        persistQueue()
        cancelSleepTimer()
    }

    internal func enqueueItem(_ item: AudioQueueItem) {
        if currentStoryTitle == nil && !item.isLoading {
            loadItem(item, autoplay: false, startFromBeginning: true)
            isPlayerVisible = true
        } else {
            queue.append(item)
            persistQueue()
            if !isPlayerVisible { isPlayerVisible = true }
        }
    }
}

internal extension AudioReaderController {
    func loadItem(
        _ item: AudioQueueItem,
        autoplay: Bool,
        startFromBeginning: Bool = false,
        restoredParagraphIndex: Int? = nil,
        restoredCharacterOffset: Int = 0
    ) {
        saveCurrentPosition()
        stopCurrentUtteranceOnly(deactivateSession: false)

        if startFromBeginning && item.storyID != 0 {
            savedPositions.removeValue(forKey: item.storyID)
            persistSavedPositions()
        }

        currentItem = item
        currentStoryID = item.storyID
        currentStoryTitle = item.storyTitle
        currentSourceDomain = item.sourceDomain
        currentUnitLabel = item.unitLabel
        activeUtteranceBaseOffset = 0
        resumeCharacterOffset = max(0, restoredCharacterOffset)
        spokenRange = nil
        refreshLockScreenArtwork(storyID: item.storyID, directory: item.artworkDirectory, domain: item.sourceDomain)

        if item.segments == nil && item.plainText.count > 2_500 {
            loadLargeItemAsync(
                item,
                autoplay: autoplay,
                startFromBeginning: startFromBeginning,
                restoredParagraphIndex: restoredParagraphIndex,
                restoredCharacterOffset: restoredCharacterOffset
            )
            return
        }

        let builtSegments: [SpokenSegment]
        if let customSegments = item.segments, !customSegments.isEmpty {
            builtSegments = customSegments
        } else {
            let parsed = [item.storyTitle] + ArticleTextPreprocessor.paragraphsForSpeech(from: item.plainText)
            builtSegments = parsed.enumerated().map { SpokenSegment(text: $0.element, chainIndex: $0.offset) }
        }
        let durations = Self.estimateParagraphDurations(for: builtSegments.map(\.text))
        applyBuiltSegments(
            builtSegments,
            durations: durations,
            storyID: item.storyID,
            autoplay: autoplay,
            startFromBeginning: startFromBeginning,
            restoredParagraphIndex: restoredParagraphIndex,
            restoredCharacterOffset: restoredCharacterOffset
        )
    }

    private func loadLargeItemAsync(
        _ item: AudioQueueItem,
        autoplay: Bool,
        startFromBeginning: Bool,
        restoredParagraphIndex: Int? = nil,
        restoredCharacterOffset: Int = 0
    ) {
        segments = []
        paragraphDurations = []
        totalDurationSeconds = 0
        totalParagraphs = 0
        currentParagraphIndex = 0
        currentUnitNumber = 1
        totalUnits = 1
        preparingStatusText = "Preparing audio..."
        isPreparingPlayback = autoplay
        isPlaying = autoplay
        let title = item.storyTitle
        let text = item.plainText
        let targetStoryID = item.storyID
        activeLoadTask?.cancel()
        activeLoadTask = Task { [weak self] in
            let (built, durations) = await Task.detached(priority: .userInitiated) {
                let parsed = [title] + ArticleTextPreprocessor.paragraphsForSpeech(from: text)
                let segs = parsed.enumerated().map { SpokenSegment(text: $0.element, chainIndex: $0.offset) }
                return (segs, AudioReaderController.estimateParagraphDurations(for: parsed))
            }.value
            guard let self, !Task.isCancelled, self.currentStoryID == targetStoryID else { return }
            self.applyBuiltSegments(
                built,
                durations: durations,
                storyID: targetStoryID,
                autoplay: autoplay,
                startFromBeginning: startFromBeginning,
                restoredParagraphIndex: restoredParagraphIndex,
                restoredCharacterOffset: restoredCharacterOffset
            )
        }
    }

    func applyBuiltSegments(
        _ builtSegments: [SpokenSegment],
        durations: [TimeInterval],
        storyID: Int,
        autoplay: Bool,
        startFromBeginning: Bool = false,
        restoredParagraphIndex: Int? = nil,
        restoredCharacterOffset: Int = 0
    ) {
        segments = builtSegments
        paragraphDurations = durations
        totalDurationSeconds = durations.reduce(0, +)
        totalParagraphs = builtSegments.count

        let rawRestored = startFromBeginning ? 0 : (restoredParagraphIndex ?? ((storyID != 0 ? savedPositions[storyID] : nil) ?? 0))
        // Never restore stuck on the final paragraph (e.g. `118 of 118`, `-0:00`) — start fresh at 0 instead.
        let restored = (builtSegments.count > 1 && rawRestored >= builtSegments.count - 1) ? 0 : rawRestored
        currentParagraphIndex = min(max(0, restored), max(0, builtSegments.count - 1))
        currentParagraphText = builtSegments.indices.contains(currentParagraphIndex) ? builtSegments[currentParagraphIndex].text : ""
        syncUnitCounters()
        let clampedOffset = min(max(0, restoredCharacterOffset), max(0, currentParagraphText.utf16.count - 1))
        activeUtteranceBaseOffset = 0
        resumeCharacterOffset = clampedOffset
        spokenRange = clampedOffset > 0 ? NSRange(location: clampedOffset, length: 0) : nil
        persistActiveItem()

        if autoplay {
            speakCurrentParagraph(fromUTF16Offset: clampedOffset, showPreparingIndicator: true)
        } else {
            isPreparingPlayback = false
            isPlaying = false
        }
    }

    func stopCurrentUtteranceOnly(deactivateSession: Bool = false) {
        activeToken = nil
        isPlaying = false
        isPreparingPlayback = false
        engine.stop(deactivateSession: deactivateSession)
    }

    func speakCurrentParagraph(fromUTF16Offset offset: Int = 0, showPreparingIndicator: Bool = false) {
        configureRemoteCommandsIfNeeded()
        guard currentParagraphIndex < segments.count else {
            playNextQueued()
            return
        }
        let fullText = segments[currentParagraphIndex].text
        currentParagraphText = fullText
        syncUnitCounters()
        saveCurrentPosition()

        let (sliceText, effectiveOffset) = sliceParagraph(fullText, fromUTF16Offset: offset)
        activeUtteranceBaseOffset = effectiveOffset
        resumeCharacterOffset = effectiveOffset
        spokenRange = NSRange(location: effectiveOffset, length: 0)

        let token = UUID()
        activeToken = token
        isPlaying = true
        preparingStatusText = "Preparing voice..."
        isPreparingPlayback = showPreparingIndicator
        engine.speak(text: sliceText, rate: playbackRate, voiceIdentifier: selectedVoiceIdentifier, token: token)
        updateNowPlayingInfo()
    }

    func syncUnitCounters() {
        guard !segments.isEmpty else {
            currentUnitNumber = 1
            totalUnits = 1
            return
        }
        let clamped = min(max(0, currentParagraphIndex), segments.count - 1)
        let uniqueChains = Set(segments.map(\.chainIndex))
        totalUnits = max(1, uniqueChains.count)
        let sortedChains = uniqueChains.sorted()
        let currentChain = segments[clamped].chainIndex
        if let pos = sortedChains.firstIndex(of: currentChain) {
            currentUnitNumber = pos + 1
        } else {
            currentUnitNumber = clamped + 1
        }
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
