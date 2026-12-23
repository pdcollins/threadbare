@testable import AudioReader
import AVFAudio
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
    }
}
