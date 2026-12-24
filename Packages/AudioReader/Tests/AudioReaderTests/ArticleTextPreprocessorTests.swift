@testable import AudioReader
import AVFAudio
import HNCore
import Testing

@Test func skipsCodeLinesAndCleansURLs() {
    let sample = """
    Welcome to the technical deep dive.
    func main() { const x = 1; };
    Check out https://news.ycombinator.com for details.
    """
    let paragraphs = ArticleTextPreprocessor.paragraphsForSpeech(from: sample)
    #expect(paragraphs.count == 3)
    #expect(paragraphs[1] == "Code snippet skipped.")
    #expect(!paragraphs[2].contains("https://"))
}

@Test func mapsPlaybackSpeedMultipliersWithinBounds() {
    let slow = AudioReaderController.utteranceRate(forSpeedMultiplier: 0.75)
    let normal = AudioReaderController.utteranceRate(forSpeedMultiplier: 1.0)
    let fast = AudioReaderController.utteranceRate(forSpeedMultiplier: 2.0)

    #expect(slow >= AVSpeechUtteranceMinimumSpeechRate)
    #expect(slow < normal)
    #expect(normal < fast)
    #expect(fast <= AVSpeechUtteranceMaximumSpeechRate)
}

@Test func stripsHTMLTagsAndEntitiesForSelfPosts() {
    let html = "<p>What&#x27;s your favorite &amp; cleanest setup?</p><p>Visit <a href=\"https://example.com\">example</a>.</p>"
    let paragraphs = ArticleTextPreprocessor.paragraphsForSpeech(from: html)
    #expect(paragraphs == ["What's your favorite & cleanest setup?", "Visit example."])
}

@Test func splitsLongSingleLineTextIntoSentenceChunks() {
    let longLine = (1...12)
        .map { "Sentence number \($0) explains an interesting technical detail about offline systems." }
        .joined(separator: " ")
    let chunks = ArticleTextPreprocessor.paragraphsForSpeech(from: longLine)
    #expect(chunks.count >= 3)
    #expect(chunks.allSatisfy { !$0.isEmpty })
}

@Suite(.serialized)
struct AudioReaderControllerTests {
    @Test func formatsCommentChainsAndSkipsByTopLevelThread() async {
        let comments = [
            Comment(id: 1, storyID: 50, parentID: 50, author: "alice", textHTML: "<p>Root one.</p>", createdAt: .now, depth: 0, sortOrder: 0),
            Comment(id: 2, storyID: 50, parentID: 1, author: "bob", textHTML: "<p>Reply to Alice.</p>", createdAt: .now, depth: 1, sortOrder: 1),
            Comment(id: 3, storyID: 50, parentID: 2, author: "carol", textHTML: "<p>Nested reply.</p>", createdAt: .now, depth: 2, sortOrder: 2),
            Comment(id: 4, storyID: 50, parentID: 1, author: "dave", textHTML: "<p>Also replying to root.</p>", createdAt: .now, depth: 1, sortOrder: 3),
            Comment(id: 5, storyID: 50, parentID: 50, author: "eve", textHTML: "<p>Second thread.</p>", createdAt: .now, depth: 0, sortOrder: 4)
        ]

        let segments = CommentSpeechFormatter.segments(from: comments, storyAuthor: "op")
        #expect(segments.count == 5)
        #expect(segments[0].text.hasPrefix("alice commented:"))
        #expect(segments[1].text.hasPrefix("bob replied:"))
        #expect(segments[3].text.hasPrefix("Replying to alice, dave wrote:"))
        #expect(segments[0].chainIndex == 0)
        #expect(segments[3].chainIndex == 0)
        #expect(segments[4].chainIndex == 1)

        await MainActor.run {
            let controller = AudioReaderController()
            controller.stop()
            controller.playCommentsNow(storyID: Int.random(in: 100_000_000...900_000_000), storyTitle: "Demo", storyAuthor: "op", comments: comments)
            controller.pause()
            #expect(controller.currentUnitLabel == "Thread")
            #expect(controller.totalUnits == 2)
            #expect(controller.currentUnitNumber == 1)
            controller.skipForwardParagraph()
            #expect(controller.currentUnitNumber == 2)
            controller.skipBackwardParagraph()
            #expect(controller.currentUnitNumber == 1)
            controller.stop()
            controller.persistSessionState()
        }
    }

    @Test func estimatesPositiveDurationsAndQueueReordering() async {
        let durations = AudioReaderController.estimateParagraphDurations(for: [
            "Short title",
            String(repeating: "word ", count: 58)
        ])
        #expect(durations.count == 2)
        #expect(durations[0] >= 1.0)
        #expect(durations[1] > 18.0)

        await MainActor.run {
            let controller = AudioReaderController()
            controller.stop()
            let storyID = Int.random(in: 100_000_000...900_000_000)
            controller.openOrToggle(storyID: storyID, storyTitle: "Story A", plainText: "First.\nSecond.\nThird.")
            #expect(controller.isPlayerVisible)
            #expect(!controller.isPlaying)
            #expect(controller.totalDurationSeconds > 3.0)

            controller.skipForwardParagraph()
            #expect(controller.currentParagraphIndex == 1)
            controller.dismissPlayer()
            #expect(!controller.isPlayerVisible)

            // Reopening restores exact saved paragraph without autoplaying
            controller.openOrToggle(storyID: storyID, storyTitle: "Story A", plainText: "First.\nSecond.\nThird.")
            #expect(controller.isPlayerVisible)
            #expect(!controller.isPlaying)
            #expect(controller.currentParagraphIndex == 1)

            // Scrubbing seeks cleanly to target paragraph
            controller.seek(toElapsedSeconds: controller.totalDurationSeconds - 0.1)
            #expect(controller.currentParagraphIndex == controller.totalParagraphs - 1)

            // Queue reorder and remove
            controller.enqueue(storyID: 1, storyTitle: "Queued 1", plainText: "Body one.")
            controller.enqueue(storyID: 2, storyTitle: "Queued 2", plainText: "Body two.")
            controller.moveQueueItems(fromOffsets: IndexSet(integer: 1), toOffset: 0)
            #expect(controller.queue.map(\.storyTitle) == ["Queued 2", "Queued 1"])
            controller.removeQueueItem(id: controller.queue[0].id)
            #expect(controller.queue.map(\.storyTitle) == ["Queued 1"])
            controller.stop()
            controller.persistSessionState()
        }
    }

    @Test func switchingToDifferentStoryResetsToBeginningAndVoicePersists() async {
        let voiceKey = "threadbare.audio.selectedVoiceIdentifier.v1"
        let speedKey = "threadbare.audio.playbackSpeedMultiplier.v1"
        let previousVoice = UserDefaults.standard.string(forKey: voiceKey)
        let previousSpeed = UserDefaults.standard.object(forKey: speedKey)
        defer {
            if let previousVoice {
                UserDefaults.standard.set(previousVoice, forKey: voiceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: voiceKey)
            }
            if let previousSpeed {
                UserDefaults.standard.set(previousSpeed, forKey: speedKey)
            } else {
                UserDefaults.standard.removeObject(forKey: speedKey)
            }
        }

        await MainActor.run {
            let controller = AudioReaderController()
            controller.stop()
            controller.selectedVoiceIdentifier = "com.apple.voice.enhanced.en-US.TestVoice"
            controller.playbackSpeedMultiplier = 1.5

            // Verify a newly instantiated controller restores the persisted voice and speed
            let restored = AudioReaderController()
            #expect(restored.selectedVoiceIdentifier == "com.apple.voice.enhanced.en-US.TestVoice")
            #expect(restored.playbackSpeedMultiplier == 1.5)
            restored.stop()

            // Pause mid-way through Story A, then Listen Now on Story B -> must start at paragraph 0
            let storyA = Int.random(in: 100_000_000...500_000_000)
            let storyB = storyA + 1
            controller.openOrToggle(storyID: storyA, storyTitle: "Story A", plainText: "A1.\nA2.\nA3.")
            controller.skipForwardParagraph()
            #expect(controller.currentParagraphIndex == 1)
            controller.pause()

            // Even if Story B previously had a saved mid-article position, switching to it via playNow resets to 0
            controller.playNow(storyID: storyB, storyTitle: "Story B", plainText: "B1.\nB2.\nB3.")
            controller.pause()
            #expect(controller.currentStoryID == storyB)
            #expect(controller.currentParagraphIndex == 0)
            controller.stop()
            controller.persistSessionState()
        }
    }

    @Test func persistsQueueSupportsSleepTimerAndStartsFromChosenComment() async {
        let queueKey = "threadbare.audio.persistedQueue.v1"
        let previousQueue = UserDefaults.standard.data(forKey: queueKey)
        defer {
            if let previousQueue {
                UserDefaults.standard.set(previousQueue, forKey: queueKey)
            } else {
                UserDefaults.standard.removeObject(forKey: queueKey)
            }
        }

        let restored = await MainActor.run { () -> AudioReaderController in
            let controller = AudioReaderController()
            controller.stop()
            controller.openOrToggle(storyID: 901, storyTitle: "Current", plainText: "Body.")
            controller.enqueue(storyID: 902, storyTitle: "Persisted Story", plainText: "Queued text.")
            #expect(controller.queue.count == 1)
            controller.persistSessionState()
            return AudioReaderController()
        }
        await restored.waitForSessionRestore()

        await MainActor.run {
            #expect(restored.queue.map(\.storyTitle) == ["Persisted Story"])

            restored.setSleepTimer(.minutes(15))
            #expect(restored.sleepTimerOption == .minutes(15))
            #expect((restored.sleepTimerRemainingSeconds ?? 0) > 800)
            restored.cancelSleepTimer()
            #expect(restored.sleepTimerOption == .off)
            #expect(restored.sleepTimerRemainingSeconds == nil)

            let comments = [
                Comment(id: 10, storyID: 903, parentID: 903, author: "alice", textHTML: "<p>First.</p>", createdAt: .now, depth: 0, sortOrder: 0),
                Comment(id: 20, storyID: 903, parentID: 903, author: "bob", textHTML: "<p>Second.</p>", createdAt: .now, depth: 0, sortOrder: 1)
            ]
            restored.playCommentsFrom(commentID: 20, storyID: 903, storyTitle: "Thread", storyAuthor: "op", comments: comments)
            restored.pause()
            #expect(restored.currentParagraphText.contains("bob"))
            restored.stop()
            restored.persistSessionState()
        }
    }
}
