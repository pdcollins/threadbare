import Foundation
import HNCore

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
        AudioQueueItem(
            storyID: storyID,
            storyTitle: storyTitle,
            plainText: plainText,
            segments: segments,
            unitLabel: unitLabel,
            sourceDomain: sourceDomain,
            artworkDirectory: artworkDirectoryPath.map { URL(fileURLWithPath: $0) }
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
            let totalSeconds = TimeInterval(mins * 60)
            sleepTimerRemainingSeconds = totalSeconds
            sleepTimerTask = Task { @MainActor [weak self] in
                var remaining = totalSeconds
                while remaining > 0 && !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, !Task.isCancelled else { return }
                    remaining = max(0, remaining - 1)
                    self.sleepTimerRemainingSeconds = remaining
                }
                guard let self, !Task.isCancelled else { return }
                self.sleepTimerOption = .off
                self.sleepTimerRemainingSeconds = nil
                self.sleepTimerTask = nil
                self.pause()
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

    /// Persists both the active listening item (with exact paragraph & word offset) and Up Next queue.
    func persistSessionState() {
        saveCurrentPosition()
        persistActiveItem()
        persistQueue()
    }

    internal func persistActiveItem() {
        guard let currentItem, !currentItem.isLoading else {
            UserDefaults.standard.removeObject(forKey: savedActiveItemKey)
            return
        }
        let state = PersistedActiveAudioState(
            item: PersistedQueueItem(from: currentItem),
            paragraphIndex: currentParagraphIndex,
            characterOffset: resumeCharacterOffset
        )
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: savedActiveItemKey)
        }
    }

    internal func persistQueue() {
        let readyItems = queue.filter { !$0.isLoading }.prefix(25).map { PersistedQueueItem(from: $0) }
        if readyItems.isEmpty {
            UserDefaults.standard.removeObject(forKey: savedQueueKey)
            return
        }
        if let data = try? JSONEncoder().encode(Array(readyItems)) {
            UserDefaults.standard.set(data, forKey: savedQueueKey)
        }
    }

    internal func restorePersistedSession() {
        restorePersistedQueue()
        guard let data = UserDefaults.standard.data(forKey: savedActiveItemKey),
              let saved = try? JSONDecoder().decode(PersistedActiveAudioState.self, from: data) else {
            return
        }
        loadItem(
            saved.item.toQueueItem(),
            autoplay: false,
            startFromBeginning: false,
            restoredParagraphIndex: saved.paragraphIndex,
            restoredCharacterOffset: saved.characterOffset
        )
    }

    internal func restorePersistedQueue() {
        guard let data = UserDefaults.standard.data(forKey: savedQueueKey),
              let decoded = try? JSONDecoder().decode([PersistedQueueItem].self, from: data) else {
            return
        }
        queue = decoded.map { $0.toQueueItem() }
    }
}
