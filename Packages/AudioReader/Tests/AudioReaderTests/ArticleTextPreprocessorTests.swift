import Testing
@testable import AudioReader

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
