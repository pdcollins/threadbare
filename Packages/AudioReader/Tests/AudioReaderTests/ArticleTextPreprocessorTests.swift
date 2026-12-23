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
