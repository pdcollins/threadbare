import Foundation
import HNCore

public struct SpokenSegment: Codable, Sendable, Equatable {
    public let text: String
    public let chainIndex: Int
    public let commentID: Int?

    public init(text: String, chainIndex: Int, commentID: Int? = nil) {
        self.text = text
        self.chainIndex = chainIndex
        self.commentID = commentID
    }
}

/// Converts a flattened DFS Hacker News comment tree into natural spoken segments
/// grouped by top-level comment chain so Forward/Back jump cleanly between chains
/// while preserving clear speaker & branch-return cues.
public enum CommentSpeechFormatter {
    public static func segments(from comments: [Comment], storyAuthor: String) -> [SpokenSegment] {
        var authorByID: [Int: String] = [:]
        authorByID.reserveCapacity(comments.count)
        for comment in comments where !comment.isDeleted {
            authorByID[comment.id] = comment.author
        }

        var result: [SpokenSegment] = []
        var chainIndex = -1
        var previousDepth = -1
        var chainHasSpokenComment = false

        for comment in comments {
            if comment.depth == 0 {
                chainIndex += 1
                previousDepth = -1
                chainHasSpokenComment = false
            }
            guard !comment.isDeleted else { continue }

            let cleanedBody = cleanCommentBody(comment.textHTML)
            guard !cleanedBody.isEmpty else { continue }

            let effectiveChain = max(0, chainIndex)
            let speaker = comment.author == storyAuthor ? "\(comment.author), the poster," : comment.author
            let prefix: String
            if comment.depth == 0 || !chainHasSpokenComment {
                prefix = "\(speaker) commented: "
            } else if comment.depth > previousDepth {
                prefix = "\(speaker) replied: "
            } else if let parentID = comment.parentID, let parentAuthor = authorByID[parentID] {
                prefix = "Replying to \(parentAuthor), \(speaker) wrote: "
            } else {
                prefix = "\(speaker) replied: "
            }

            let spokenChunks = ArticleTextPreprocessor.paragraphsForSpeech(from: cleanedBody)
            for (idx, chunk) in spokenChunks.enumerated() {
                let text = idx == 0 ? prefix + chunk : chunk
                result.append(SpokenSegment(text: text, chainIndex: effectiveChain, commentID: comment.id))
            }

            previousDepth = comment.depth
            chainHasSpokenComment = true
        }

        return result
    }

    private static func cleanCommentBody(_ html: String) -> String {
        let stripped = html
            .replacingOccurrences(of: "<p>", with: "\n")
            .replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x2F;", with: "/")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&nbsp;", with: " ")

        return stripped
            .components(separatedBy: .newlines)
            .map { line -> String in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix(">") {
                    let quoted = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                    return quoted.isEmpty ? "" : "Quote: \(quoted)"
                }
                return trimmed
            }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}

public extension AudioReaderController {
    /// Opens the player bar and starts playing immediately.
    /// Reopening the same story resumes where you left off; switching to a different story starts from the beginning.
    func playNow(
        storyID: Int,
        storyTitle: String,
        plainText: String,
        sourceDomain: String? = nil,
        artworkDirectory: URL? = nil
    ) {
        activeLoadTask?.cancel()
        if currentStoryID == storyID && !segments.isEmpty {
            isPlayerVisible = true
            if !isPlaying { resume() }
            return
        }
        let isSwitchingToDifferentStory = currentStoryID != nil && currentStoryID != storyID
        let item = AudioQueueItem(
            storyID: storyID,
            storyTitle: storyTitle,
            plainText: plainText,
            sourceDomain: sourceDomain,
            artworkDirectory: artworkDirectory
        )
        loadItem(item, autoplay: true, startFromBeginning: isSwitchingToDifferentStory)
        isPlayerVisible = true
    }

    /// Immediately opens the player bar with a preparing ring while downloading/processing an uncached article,
    /// then autoplays as soon as the clean article text is ready.
    func prepareAndPlay(
        storyID: Int,
        storyTitle: String,
        sourceDomain: String? = nil,
        artworkDirectory: URL? = nil,
        statusText: String = "Downloading post...",
        resolveText: @escaping @Sendable () async -> String?
    ) {
        let isSwitchingToDifferentStory = currentStoryID != nil && currentStoryID != storyID
        activeLoadTask?.cancel()
        saveCurrentPosition()
        stopCurrentUtteranceOnly(deactivateSession: false)

        currentStoryID = storyID
        currentStoryTitle = storyTitle
        currentSourceDomain = sourceDomain
        currentUnitLabel = "Paragraph"
        segments = []
        paragraphDurations = []
        totalDurationSeconds = 0
        totalParagraphs = 0
        currentParagraphIndex = 0
        currentUnitNumber = 1
        totalUnits = 1
        activeUtteranceBaseOffset = 0
        resumeCharacterOffset = 0
        spokenRange = nil
        preparingStatusText = statusText
        isPreparingPlayback = true
        isPlaying = true
        isPlayerVisible = true

        activeLoadTask = Task { [weak self] in
            let resolved = await resolveText()
            guard let self, !Task.isCancelled, self.currentStoryID == storyID, self.isPlayerVisible else { return }
            guard let finalText = resolved, !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.stopCurrentUtteranceOnly(deactivateSession: true)
                self.currentStoryID = nil
                self.currentStoryTitle = nil
                self.isPlayerVisible = false
                self.showPlaybackNotice("Couldn't download post for audio playback.")
                return
            }
            let item = AudioQueueItem(
                storyID: storyID,
                storyTitle: storyTitle,
                plainText: finalText,
                sourceDomain: sourceDomain,
                artworkDirectory: artworkDirectory
            )
            self.loadItem(item, autoplay: true, startFromBeginning: isSwitchingToDifferentStory)
        }
    }

    func openOrToggle(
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

    func playCommentsNow(
        storyID: Int,
        storyTitle: String,
        storyAuthor: String,
        comments: [Comment],
        sourceDomain: String? = nil,
        artworkDirectory: URL? = nil
    ) {
        let formatted = CommentSpeechFormatter.segments(from: comments, storyAuthor: storyAuthor)
        guard !formatted.isEmpty else { return }
        activeLoadTask?.cancel()
        let commentsID = -abs(storyID)
        if currentStoryID == commentsID && !segments.isEmpty {
            isPlayerVisible = true
            if !isPlaying { resume() }
            return
        }
        let isSwitchingToDifferentStory = currentStoryID != nil && currentStoryID != commentsID
        let item = AudioQueueItem(
            storyID: commentsID,
            storyTitle: "Comments: \(storyTitle)",
            plainText: "",
            segments: formatted,
            unitLabel: "Thread",
            sourceDomain: sourceDomain ?? "Hacker News",
            artworkDirectory: artworkDirectory
        )
        loadItem(item, autoplay: true, startFromBeginning: isSwitchingToDifferentStory)
        isPlayerVisible = true
    }

    func enqueueComments(
        storyID: Int,
        storyTitle: String,
        storyAuthor: String,
        comments: [Comment],
        sourceDomain: String? = nil,
        artworkDirectory: URL? = nil
    ) {
        let formatted = CommentSpeechFormatter.segments(from: comments, storyAuthor: storyAuthor)
        guard !formatted.isEmpty else { return }
        let item = AudioQueueItem(
            storyID: -abs(storyID),
            storyTitle: "Comments: \(storyTitle)",
            plainText: "",
            segments: formatted,
            unitLabel: "Thread",
            sourceDomain: sourceDomain ?? "Hacker News",
            artworkDirectory: artworkDirectory
        )
        enqueueItem(item)
    }

    @discardableResult
    func enqueueLoadingPlaceholder(
        storyID: Int,
        storyTitle: String,
        sourceDomain: String? = nil,
        artworkDirectory: URL? = nil,
        status: String = "Downloading..."
    ) -> UUID {
        let item = AudioQueueItem(
            storyID: storyID,
            storyTitle: storyTitle,
            plainText: "",
            sourceDomain: sourceDomain,
            artworkDirectory: artworkDirectory,
            isLoading: true,
            loadingStatus: status
        )
        queue.append(item)
        if !isPlayerVisible { isPlayerVisible = true }
        return item.id
    }

    func updateQueuedItemStatus(id: UUID, status: String) {
        guard let idx = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[idx].loadingStatus = status
    }

    func completeQueuedItem(id: UUID, plainText: String, artworkDirectory: URL? = nil) {
        guard let idx = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[idx].plainText = plainText
        if let artworkDirectory { queue[idx].artworkDirectory = artworkDirectory }
        queue[idx].isLoading = false
        queue[idx].loadingStatus = nil
        queue[idx].estimatedMinutes = AudioQueueItem.fastEstimatedMinutes(plainText: plainText, segments: nil, isLoading: false)
        if currentStoryTitle == nil {
            let ready = queue.remove(at: idx)
            loadItem(ready, autoplay: false)
        }
        persistQueue()
    }

    func enqueue(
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
        enqueueItem(item)
    }
}
