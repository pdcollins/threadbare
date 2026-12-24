import Foundation
import HNCore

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
        let charCount = segments.map { $0.reduce(0) { $0 + $1.text.count } } ?? plainText.count
        return max(1, Int(round(Double(charCount) / 960.0)))
    }
}

public enum SleepTimerOption: Equatable, Sendable, Hashable {
    case off
    case minutes(Int)
    case endOfArticle

    public var label: String {
        switch self {
        case .off: "Off"
        case let .minutes(mins): "\(mins) Minutes"
        case .endOfArticle: "End of Post"
        }
    }

    public static let menuChoices: [SleepTimerOption] = [
        .minutes(15),
        .minutes(30),
        .minutes(45),
        .endOfArticle
    ]
}

private struct PersistedQueueItem: Codable {
    let storyID: Int
    let storyTitle: String
    let plainText: String
    let segments: [SpokenSegment]?
    let unitLabel: String
    let sourceDomain: String?
    let artworkDirectoryPath: String?

    init(from item: AudioQueueItem) {
        self.storyID = item.storyID
        self.storyTitle = item.storyTitle
        self.plainText = item.plainText
        self.segments = item.segments
        self.unitLabel = item.unitLabel
        self.sourceDomain = item.sourceDomain
        self.artworkDirectoryPath = item.artworkDirectory?.path
    }

    func toQueueItem() -> AudioQueueItem {
        let resolvedArtwork: URL? = artworkDirectoryPath.flatMap { path in
            FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        return AudioQueueItem(
            storyID: storyID,
            storyTitle: storyTitle,
            plainText: plainText,
            segments: segments,
            unitLabel: unitLabel,
            sourceDomain: sourceDomain,
            artworkDirectory: resolvedArtwork
        )
    }
}

private struct PersistedActiveAudioState: Codable {
    let item: PersistedQueueItem
    let paragraphIndex: Int
    let characterOffset: Int
}

public extension AudioReaderController {
    func setSleepTimer(_ option: SleepTimerOption) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerOption = option

        switch option {
        case .off:
            sleepTimerRemainingSeconds = nil
        case .endOfArticle:
            sleepTimerRemainingSeconds = nil
        case let .minutes(mins):
            guard mins > 0 else {
                sleepTimerOption = .off
                sleepTimerRemainingSeconds = nil
                return
            }
            let fireDate = Date.now.addingTimeInterval(TimeInterval(mins * 60))
            sleepTimerRemainingSeconds = max(0, fireDate.timeIntervalSinceNow)
            sleepTimerTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    let remaining = fireDate.timeIntervalSinceNow
                    if remaining <= 0 { break }
                    self?.sleepTimerRemainingSeconds = remaining
                    try? await Task.sleep(for: .seconds(min(1.0, remaining)))
                }
                guard let self, !Task.isCancelled else { return }
                self.sleepTimerOption = .off
                self.sleepTimerRemainingSeconds = nil
                self.sleepTimerTask = nil
                self.activeLoadTask?.cancel()
                if let range = self.spokenRange {
                    self.resumeCharacterOffset = range.location
                }
                self.stopCurrentUtteranceOnly(deactivateSession: true)
                self.saveCurrentPosition()
                self.persistActiveItem()
                self.updateNowPlayingInfo()
                self.showPlaybackNotice("Sleep timer paused audio playback.")
            }
        }
    }

    func cancelSleepTimer() {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerOption = .off
        sleepTimerRemainingSeconds = nil
    }

    func showPlaybackNotice(_ message: String) {
        noticeDismissTask?.cancel()
        playbackNotice = message
        noticeDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4.0))
            guard !Task.isCancelled else { return }
            self?.playbackNotice = nil
        }
    }

    func dismissPlaybackNotice() {
        noticeDismissTask?.cancel()
        playbackNotice = nil
    }

    /// Starts narrating a story's comment tree beginning directly at a chosen comment ID.
    func playCommentsFrom(
        commentID: Int,
        storyID: Int,
        storyTitle: String,
        storyAuthor: String,
        comments: [Comment],
        sourceDomain: String? = nil,
        artworkDirectory: URL? = nil
    ) {
        let formatted = CommentSpeechFormatter.segments(from: comments, storyAuthor: storyAuthor)
        guard !formatted.isEmpty else { return }
        let startIndex = formatted.firstIndex(where: { $0.commentID == commentID }) ?? 0
        let sliced = Array(formatted[startIndex...])
        activeLoadTask?.cancel()
        let item = AudioQueueItem(
            storyID: -abs(storyID),
            storyTitle: "Comments: \(storyTitle)",
            plainText: "",
            segments: sliced,
            unitLabel: "Thread",
            sourceDomain: sourceDomain ?? "Hacker News",
            artworkDirectory: artworkDirectory
        )
        loadItem(item, autoplay: true, startFromBeginning: true)
        isPlayerVisible = true
    }

    /// Persists both the active listening item (with exact paragraph & word offset) and Up Next queue,
    /// flushing pending disk writes so app backgrounding/termination never loses playback state.
    func persistSessionState() {
        saveCurrentPosition()
        persistActiveItem()
        persistQueue()
        Self.persistenceQueue.sync {}
    }

    /// Awaits completion of the asynchronous persisted-session restore started during initialization.
    func waitForSessionRestore() async {
        await restoreSessionTask?.value
    }

    func stop() {
        restoreSessionTask?.cancel()
        restoreSessionTask = nil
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

    nonisolated private static let persistenceQueue = DispatchQueue(label: "com.threadbare.audio.persistence", qos: .utility)

    private static var persistenceDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("ThreadbareAudio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var activeItemFileURL: URL {
        persistenceDirectory.appendingPathComponent("active_item.json")
    }

    private static var queueFileURL: URL {
        persistenceDirectory.appendingPathComponent("queue.json")
    }

    internal func persistActiveItem() {
        let state: PersistedActiveAudioState? = {
            guard let currentItem, !currentItem.isLoading else { return nil }
            return PersistedActiveAudioState(
                item: PersistedQueueItem(from: currentItem),
                paragraphIndex: currentParagraphIndex,
                characterOffset: resumeCharacterOffset
            )
        }()
        let fileURL = Self.activeItemFileURL
        Self.persistenceQueue.async {
            if let state, let data = try? JSONEncoder().encode(state) {
                try? data.write(to: fileURL, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    internal func persistQueue() {
        let readyItems = Array(queue.filter { !$0.isLoading }.prefix(25).map { PersistedQueueItem(from: $0) })
        let fileURL = Self.queueFileURL
        Self.persistenceQueue.async {
            if readyItems.isEmpty {
                try? FileManager.default.removeItem(at: fileURL)
            } else if let data = try? JSONEncoder().encode(readyItems) {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    internal func restorePersistedSessionAsync() {
        let activeKey = savedActiveItemKey
        let queueKey = savedQueueKey
        let activeFile = Self.activeItemFileURL
        let queueFile = Self.queueFileURL
        restoreSessionTask = Task.detached(priority: .utility) { [weak self] in
            // Serialize reads behind any queued writes on `persistenceQueue` and migrate legacy UserDefaults payloads.
            let (queueData, activeData): (Data?, Data?) = Self.persistenceQueue.sync {
                let qData: Data? = (try? Data(contentsOf: queueFile)) ?? {
                    guard let legacy = UserDefaults.standard.data(forKey: queueKey) else { return nil }
                    try? legacy.write(to: queueFile, options: .atomic)
                    UserDefaults.standard.removeObject(forKey: queueKey)
                    return legacy
                }()
                let aData: Data? = (try? Data(contentsOf: activeFile)) ?? {
                    guard let legacy = UserDefaults.standard.data(forKey: activeKey) else { return nil }
                    try? legacy.write(to: activeFile, options: .atomic)
                    UserDefaults.standard.removeObject(forKey: activeKey)
                    return legacy
                }()
                return (qData, aData)
            }
            let restoredQueue = queueData.flatMap { try? JSONDecoder().decode([PersistedQueueItem].self, from: $0) }
                .map { $0.map { $0.toQueueItem() } }
            let restoredActive = activeData.flatMap { try? JSONDecoder().decode(PersistedActiveAudioState.self, from: $0) }
            await MainActor.run {
                guard let self, !Task.isCancelled else { return }
                if let restoredQueue, self.queue.isEmpty {
                    self.queue = restoredQueue
                }
                if let restoredActive, self.currentStoryTitle == nil {
                    self.loadItem(
                        restoredActive.item.toQueueItem(),
                        autoplay: false,
                        startFromBeginning: false,
                        restoredParagraphIndex: restoredActive.paragraphIndex,
                        restoredCharacterOffset: restoredActive.characterOffset
                    )
                }
            }
        }
    }
}
