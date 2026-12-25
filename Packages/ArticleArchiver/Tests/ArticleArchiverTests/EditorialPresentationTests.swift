@testable import ArticleArchiver
import Foundation
import SwiftSoup
import Testing

@Test func preprocessorReplacesYouTubeAndInteractiveWidgetsWithPlaceholderCards() throws {
    let html = """
    <html><body><article>
      <p>Intro paragraph about scientific discovery.</p>
      <iframe src="https://www.youtube.com/embed/dQw4w9WgXcQ" title="Starship Launch Replay" width="640" height="360"></iframe>
      <iframe src="https://magnonatlas.mistral.ai/embed" title="Magnonatlas Interactive Explorer" width="800" height="500"></iframe>
      <iframe src="https://doubleclick.net/ad" width="300" height="250"></iframe>
    </article></body></html>
    """
    let prepared = ArticleHTMLPreprocessor.prepareForReadability(
        html: html,
        baseURL: URL(string: "https://mistral.ai/news/mistral-discovery/")!
    )
    #expect(prepared.contains("tb-embed-video"))
    #expect(prepared.contains("Starship Launch Replay"))
    #expect(prepared.contains("https://www.youtube.com/watch?v=dQw4w9WgXcQ"))
    #expect(prepared.contains("tb-embed-interactive"))
    #expect(prepared.contains("Magnonatlas Interactive Explorer"))
    #expect(!prepared.contains("doubleclick.net"))
}

@Test func sanitizerWrapsLiveBlogTimestampsAndTweetsInThemedCards() throws {
    let html = """
    <div>
      <p>2026-12-22T19:49:00.000Z</p>
      <h3>Starship Catch Complete</h3>
      <p>With Ship 43's successful landing, our coverage comes to a close.</p>
      <p>2026-12-22T19:40:09.193Z</p>
      <h3>Starship nears landing catch attempt</h3>
      <blockquote class="twitter-tweet"><p>Tower arms closing!</p>— SpaceX (@SpaceX) <a href="https://x.com/SpaceX/status/12345">Dec 22</a></blockquote>
    </div>
    """
    let doc = try SwiftSoup.parse(html)
    try ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: "Starship Flight 16")
    let cleaned = try doc.body()?.html() ?? ""

    #expect(try doc.select("section.tb-card.tb-live-entry").size() == 2)
    #expect(try doc.select(".tb-entry-time").size() == 2)
    #expect(try doc.select(".tb-card.tb-tweet").size() == 1)
    #expect(cleaned.contains("Starship Catch Complete"))
    #expect(cleaned.contains("@SpaceX"))
}

@Test func tweetCardFormatterParsesAuthorHandleDatePermalinkAndStripsPicLinks() throws {
    let html = """
    <article>
      <blockquote class="twitter-tweet">
        <p lang="en" dir="ltr">Tower has caught Ship 43! <a href="https://t.co/xyz">pic.twitter.com/xyz</a></p>
        &mdash; SpaceX (@SpaceX) <a href="https://twitter.com/SpaceX/status/18709123456?ref_src=twsrc%5Etfw">December 22, 2026</a>
      </blockquote>
    </article>
    """
    let doc = try SwiftSoup.parse(html)
    try ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: "Starship Flight 16")
    let cleaned = try doc.body()?.html() ?? ""

    #expect(try doc.select(".tb-card.tb-tweet").size() == 1)
    #expect(try doc.select(".tb-tweet-badge").text() == "S")
    #expect(try doc.select(".tb-tweet-name").text() == "SpaceX")
    #expect(try doc.select(".tb-tweet-handle").text() == "@SpaceX")
    #expect(try doc.select(".tb-tweet-date").text() == "December 22, 2026")
    #expect(cleaned.contains("https://x.com/SpaceX/status/18709123456"))
    #expect(!cleaned.contains("ref_src"))
    #expect(!cleaned.contains("pic.twitter.com/xyz"))
    #expect(cleaned.contains("Tower has caught Ship 43!"))
}

@Test func storageCapFormattingAndDownloadDefaults() {
    #expect(DownloadSettings.formattedStorageCap(megabytes: 500) == "500 MB")
    #expect(DownloadSettings.formattedStorageCap(megabytes: 900) == "900 MB")
    #expect(DownloadSettings.formattedStorageCap(megabytes: 1_000) == "1 GB")
    #expect(DownloadSettings.formattedStorageCap(megabytes: 1_100) == "1.1 GB")
    #expect(DownloadSettings.formattedStorageCap(megabytes: 2_000) == "2 GB")

    let defaults = DownloadSettings()
    #expect(defaults.cadence == .daily)
    #expect(defaults.storiesPerSync == 10)
    #expect(defaults.maxCommentsPerStory == 10_000)
    #expect(defaults.archiveMode == .fullWebArchive)
}

@Test func sanitizerStripsCNNVideoAdFeedbackDuplicatesAndWrapsTablesWithCheckmarks() throws {
    let rawHTML = """
    <article>
      <p>Video Ad Feedback</p>
      <p>SpaceX's Starship lands safely in Texas</p>
      <p>4:06 · Source: CNN</p>
      <p>SpaceX's Starship lands safely in Texas</p>
      <p>4:06</p>
      <p>Ad Feedback</p>
      <p>Historic first: SpaceX's Starship spacecraft landed safely back at the launch tower.</p>
      <table>
        <thead><tr><th>Feature</th><th>Pro</th></tr></thead>
        <tbody><tr><td>Vibe CLI</td><td><svg class="icon-check" aria-label="included"><path d="M0 0"/></svg></td></tr></tbody>
      </table>
    </article>
    """
    let prepared = ArticleHTMLPreprocessor.prepareForReadability(
        html: rawHTML,
        baseURL: URL(string: "https://www.cnn.com/2026/12/22/spacex")!
    )
    let doc = try SwiftSoup.parse(prepared)
    try ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: "Starship Catch")
    let cleaned = try doc.body()?.html() ?? ""

    #expect(!cleaned.contains("Video Ad Feedback"))
    #expect(!cleaned.contains("Ad Feedback"))
    #expect(!cleaned.contains("Source: CNN"))
    #expect(!cleaned.contains(">4:06<"))
    #expect(cleaned.components(separatedBy: "lands safely in Texas").count == 2)
    #expect(cleaned.contains("Historic first"))
    #expect(try doc.select(".tb-table-wrap table").size() == 1)
    #expect(cleaned.contains("✓"))
}

@Test func sanitizerNormalizesGluedNYTimesDatesAndStripsEFFRelatedArticles() throws {
    let html = """
    <div>
      <p>Dec. 22, 2026Updated 9:59 p.m. ET</p>
      <p>Victory! Governor Hochul vetoed the bill threatening the open web.</p>
      <section>
        <h2>Related Articles</h2>
        <ul>
          <li><a href="https://www.eff.org/other1">Another EFF Post</a></li>
          <li><a href="https://www.eff.org/other2">More Open Web Coverage</a></li>
        </ul>
      </section>
      <h3>Share this</h3>
      <ul><li><a href="https://x.com/share">Share on X</a></li></ul>
    </div>
    """
    let doc = try SwiftSoup.parse(html)
    try ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: "Victory! NY Gov. Hochul Vetoes Threat to Open Web")
    let cleaned = try doc.body()?.html() ?? ""

    #expect(cleaned.contains("Dec. 22, 2026 · Updated 9:59 p.m. ET"))
    #expect(cleaned.contains("Governor Hochul vetoed"))
    #expect(!cleaned.contains("Related Articles"))
    #expect(!cleaned.contains("Another EFF Post"))
    #expect(!cleaned.contains("Share on X"))
}

@Test func gitHubReadmeArchiverParsesRepoURLsAndNormalizesRelativeImages() throws {
    let repoURL = URL(string: "https://github.com/apple/swift-collections")!
    let target = GitHubReadmeArchiver.parseRepositoryTarget(from: repoURL)
    #expect(target == GitHubRepoTarget(owner: "apple", repo: "swift-collections", branch: nil))

    let issueURL = URL(string: "https://github.com/apple/swift-collections/issues/42")!
    #expect(GitHubReadmeArchiver.parseRepositoryTarget(from: issueURL) == nil)

    let branchURL = URL(string: "https://github.com/apple/swift-collections/tree/main")!
    #expect(GitHubReadmeArchiver.parseRepositoryTarget(from: branchURL)?.branch == "main")

    let normalized = GitHubReadmeArchiver.normalizeGitHubReadmeHTML(
        "<h1>Title<a class=\"anchor\"><svg></svg></a></h1><img src=\"docs/arch.png\" /><a href=\"LICENSE\">License</a>",
        target: GitHubRepoTarget(owner: "apple", repo: "swift-collections", branch: "main"),
        branch: "main"
    )
    #expect(normalized.contains("https://raw.githubusercontent.com/apple/swift-collections/main/docs/arch.png"))
    #expect(normalized.contains("https://github.com/apple/swift-collections/blob/main/LICENSE"))
    #expect(!normalized.contains("<svg"))
}

@Test func sharedChatArchiverParsesClaudeShareAndRendersTranscript() throws {
    let claudeURL = URL(string: "https://claude.ai/share/0d902ed2-54a7-4197-9558-4317fb8ca8b1")!
    let target = SharedChatArchiver.parseTarget(from: claudeURL)
    #expect(target?.provider == .claude)
    #expect(target?.shareID == "0d902ed2-54a7-4197-9558-4317fb8ca8b1")

    let chatGPTURL = URL(string: "https://chatgpt.com/share/abc-123")!
    #expect(SharedChatArchiver.parseTarget(from: chatGPTURL)?.provider == .chatGPT)

    let sampleJSON = """
    {
      "snapshot_name": "Tokenizer",
      "created_by": "Umar",
      "chat_messages": [
        { "sender": "human", "content": [{ "type": "text", "text": "Write me a tokenizer." }] },
        { "sender": "assistant", "content": [{ "type": "text", "text": "Here is a **BPE** tokenizer:\\n```python\\ndef train(): pass\\n```" }] }
      ]
    }
    """
    let payload = try #require(SharedChatArchiver.parseClaudeSnapshotJSON(
        Data(sampleJSON.utf8),
        fallbackTitle: "Shared Chat",
        baseURL: claudeURL
    ))
    #expect(payload.title == "Tokenizer")
    #expect(payload.byline?.contains("Claude") == true)
    #expect(payload.html.contains("tb-chat-human"))
    #expect(payload.html.contains("tb-chat-assistant"))
    #expect(payload.html.contains("Write me a tokenizer."))
    #expect(payload.html.contains("<pre><code>def train(): pass</code></pre>"))
}

@Test func distillerCustomArticleAndSubstackNewsletterPostSurviveCleaning() throws {
    let distillHTML = """
    <!doctype html><html><head><title>Research Debt</title></head><body>
      <d-front-matter>{"title":"Research Debt"}</d-front-matter>
      <d-article>
        <h1>Research Debt</h1>
        <p>Achieving a research-level understanding of most topics is like climbing a mountain.</p>
        <p>Research distillation makes complex ideas accessible to everyone in the field.</p>
      </d-article>
      <d-appendix><p>Appendix boilerplate</p></d-appendix>
    </body></html>
    """
    let prepared = ArticleHTMLPreprocessor.prepareForReadability(
        html: distillHTML,
        baseURL: URL(string: "https://distill.pub/2017/research-debt/")!
    )
    #expect(prepared.contains("<article>"))
    #expect(!prepared.contains("Appendix boilerplate"))

    let substackHTML = """
    <html><body>
      <div class="typography newsletter-post post">
        <p>This year, I worked closely with 40 startups and hosted 25 workshops across 14 cohorts.</p>
        <p>Product-market fit for AI startups requires solving durable workflow bottlenecks.</p>
      </div>
      <div class="newsletter-signup"><p>Subscribe to my newsletter</p></div>
    </body></html>
    """
    let doc = try SwiftSoup.parse(substackHTML)
    try ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: "50 reflections on PMF")
    let cleaned = try doc.body()?.html() ?? ""
    #expect(cleaned.contains("worked closely with 40 startups"))
    #expect(!cleaned.contains("Subscribe to my newsletter"))
}

@Test func socialPostArchiverParsesXAndBlueskyAndDetectsUnsupportedDomains() throws {
    let xURL = URL(string: "https://x.com/SpaceX/status/1845442658397049011")!
    let xTarget = try #require(SocialPostArchiver.parseTarget(from: xURL))
    #expect(xTarget.platform == .xTwitter)
    #expect(xTarget.handle == "SpaceX")
    #expect(xTarget.postID == "1845442658397049011")

    let oembedJSON = """
    {"author_name":"SpaceX","html":"<blockquote class=\\"twitter-tweet\\"><p>Mechazilla caught the booster!</p>&mdash; SpaceX (@SpaceX) <a href=\\"https://x.com/SpaceX/status/1845442658397049011\\">October 13, 2024</a></blockquote>"}
    """
    let xPayload = try #require(SocialPostArchiver.parseTwitterOEmbedJSON(Data(oembedJSON.utf8), target: xTarget, fallbackTitle: "Starship Catch"))
    #expect(xPayload.html.contains("tb-tweet"))
    #expect(xPayload.plainText.contains("Mechazilla caught the booster!"))

    let bskyURL = URL(string: "https://bsky.app/profile/alice.bsky.social/post/3kxyz123")!
    let bskyTarget = try #require(SocialPostArchiver.parseTarget(from: bskyURL))
    #expect(bskyTarget.platform == .bluesky)

    let instaURL = URL(string: "https://www.instagram.com/p/abc123/")!
    #expect(SocialPostArchiver.unsupportedPlatformName(for: instaURL) == "Instagram")
    #expect(SocialPostArchiver.unsupportedPlatformName(for: URL(string: "https://x.com/SpaceX")!) == "X.com")
    #expect(SocialPostArchiver.unsupportedPlatformName(for: URL(string: "https://old.reddit.com/r/programming/")!) == "Reddit")
    #expect(SocialPostArchiver.unsupportedPlatformName(for: URL(string: "https://www.reddit.com/r/swift/")!) == "Reddit")
}

@Test func youTubeArchiverParsesWatchShortAndCaptionXML() throws {
    let watch = URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s")!
    let short = URL(string: "https://youtu.be/dQw4w9WgXcQ")!
    let shorts = URL(string: "https://youtube.com/shorts/dQw4w9WgXcQ")!
    #expect(YouTubeArchiver.parseTarget(from: watch)?.videoID == "dQw4w9WgXcQ")
    #expect(YouTubeArchiver.parseTarget(from: short)?.videoID == "dQw4w9WgXcQ")
    #expect(YouTubeArchiver.parseTarget(from: shorts)?.videoID == "dQw4w9WgXcQ")
    #expect(YouTubeArchiver.formatDuration(213) == "3:33")
    #expect(YouTubeArchiver.formatDuration(3_725) == "1:02:05")

    let sampleXML = """
    <transcript>
      <text start="0.0" dur="4.0">Welcome to the deep dive on offline-first iOS architecture and SQLite WAL tuning.</text>
      <text start="4.0" dur="3.5">Today we explore how to make reading apps feel instant on flights.</text>
    </transcript>
    """
    let parsed = try #require(YouTubeArchiver.parseCaptionXML(sampleXML))
    #expect(parsed.contains("offline-first iOS architecture"))
    #expect(parsed.contains("instant on flights"))
}

@Test func stripsLeadingSiteNavBarsPreservesVideoSlotsAndParsesFXTwitterThreads() throws {
    let navHTML = """
    <div>
      <p><a href="/">Home</a> | <a href="/benchmarks">Benchmarks</a> | <a href="/categories">Categories</a> | <a href="/atom.xml">Atom Feed</a></p>
      <p><a href="/posts/buildings">Microsoft's 1.4B Buildings</a></p>
      <p>The <a href="https://github.com/microsoft/GlobalMLBuildingFootprints">GlobalMLBuildingFootprints</a> dataset contains over 1.4 billion building polygons extracted from satellite imagery worldwide.</p>
    </div>
    """
    let doc = try SwiftSoup.parse(navHTML)
    try ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: "Microsoft's 1.4B Buildings")
    let cleaned = try doc.body()?.html() ?? ""
    #expect(!cleaned.contains("Benchmarks"))
    #expect(!cleaned.contains("Atom Feed"))
    #expect(cleaned.contains("GlobalMLBuildingFootprints"))

    let videoHTML = "<article><video controls poster=\"poster.jpg\"><source src=\"demo.mp4\" type=\"video/mp4\"></video></article>"
    let base = URL(string: "https://simonwillison.net/2026/Dec/21/claude-5-6/")!
    let preparedSlot = ArticleHTMLPreprocessor.prepareForReadability(html: videoHTML, baseURL: base, preserveDirectVideos: true)
    #expect(preparedSlot.contains("tb-video-slot"))
    #expect(preparedSlot.contains("https://simonwillison.net/2026/Dec/21/claude-5-6/demo.mp4"))

    let fxJSON = """
    {"status":{"id":"100","text":"Root post","author":{"name":"Alice","screen_name":"alice"},"media":{"photos":[{"url":"https://pbs.twimg.com/media/abc.jpg"}]},"replying_to":{"post":"99"}},"thread":[{"id":"101","text":"Follow-up tweet","author":{"name":"Alice","screen_name":"alice"}}]}
    """
    let parsedFX = try #require(SocialPostArchiver.parseFXTwitterV2JSON(Data(fxJSON.utf8)))
    #expect(parsedFX.status.photoURLs == ["https://pbs.twimg.com/media/abc.jpg"])
    #expect(parsedFX.status.replyingToPostID == "99")
    #expect(parsedFX.thread.count == 1)
    #expect(parsedFX.thread[0].text == "Follow-up tweet")
}

extension WebKitArchiverTests {
    @Test @MainActor func spaceComSeeMoreTweetCardSurvivesReadabilityAndResolvesRealHandle() async throws {
        let html = """
        <!doctype html><html><head><title>Starship Flight 16</title></head><body><article>
          <p>SpaceX CEO Elon Musk hailed the team on <a href="https://x.com/elonmusk/status/2135465970013499459">X today</a> after the historic catch of both vehicles.</p>
          <div class="see-more see-more--clipped" id="elk-2135465970013499459"><figure><blockquote class="twitter-tweet hawk-ignore" data-lang="en" cite="https://twitter.com/cantworkitout/status/2135465970013499459"><p lang="en" dir="ltr">Today marks the first time in history that an orbital rocket has been recovered in its entirety!! https://t.co/abc123<a href="https://twitter.com/cantworkitout/status/2135465970013499459">December 22, 2026</a></p></blockquote></figure></div>
          <p>Engineers celebrated at Starbase as telemetry confirmed both the booster and ship remained structurally intact after touchdown.</p>
          <div class="panel-pane pane-views-panes pane-blog-related-content-panel-pane-1">
            <h2 class="pane-title">Related Updates</h2>
            <article class="node node--teaser"><h3><a href="/other">Unrelated EFF Teaser</a></h3><p>Lots of unrelated teaser summary text here.</p></article>
          </div>
        </article></body></html>
        """
        let extracted = try await ReadabilityBridge.shared.extract(html: html, baseURL: URL(string: "https://www.space.com/news/live/starship")!)
        let content = try #require(extracted?.contentHTML)
        let doc = try SwiftSoup.parse(content)
        try ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: "Starship Flight 16")
        let cleaned = try doc.body()?.html() ?? ""

        #expect(try doc.select(".tb-tweet").size() == 1)
        #expect(try doc.select(".tb-tweet-handle").text() == "@elonmusk")
        #expect(try doc.select(".tb-tweet-date").text() == "December 22, 2026")
        #expect(cleaned.contains("https://x.com/elonmusk/status/2135465970013499459"))
        #expect(!cleaned.contains("cantworkitout"))
        #expect(!cleaned.contains("https://t.co/abc123"))
        #expect(!cleaned.contains("Related Updates"))
        #expect(!cleaned.contains("Unrelated EFF Teaser"))
    }

    @Test @MainActor func tailwindArbitrarySidebarWidthDoesNotDeleteMintlifyDocsContent() async throws {
        let mintlifyHTML = """
        <!doctype html><html><head><title>Kimi K3.2 Flash - Kimi API Platform</title></head><body>
          <div class="banner">🎉 Kimi K3.1 Pro has launched! <a href="/pro">Start exploring now!</a></div>
          <div class="sidebar left-sidebar"><a href="/docs">Navigation</a></div>
          <main id="content-container">
            <div class="flex-1 min-w-0">
              <div class="w-full pt-6 px-6 lg:ml-[max(0px,calc(50vw-(var(--content-width,40.5rem)+3rem)/2-var(--sidebar-width,14rem)))]">
                <div class="mdx-content prose" id="content">
                  <h1>Kimi K3.2 Flash Quickstart</h1>
                  <p>Get started with the Kimi K3.2 Flash API, featuring a 1M-token context window, fast reasoning effort controls, vision input, and structured tool calling.</p>
                  <p>Install the OpenAI-compatible SDK and set your API key to begin streaming responses from the Kimi K3.2 Flash endpoint immediately.</p>
                  <pre><code>curl https://api.moonshot.ai/v1/chat/completions</code></pre>
                </div>
              </div>
            </div>
          </main>
        </body></html>
        """
        let extracted = try await ReadabilityBridge.shared.extract(html: mintlifyHTML, baseURL: URL(string: "https://platform.kimi.ai/docs/guide/kimi-k3-2-flash-quickstart")!)
        let content = try #require(extracted?.contentHTML)
        let doc = try SwiftSoup.parse(content)
        try ArticleHTMLSanitizer.cleanDocument(doc, articleTitle: "Kimi K3.2 Flash - Kimi API Platform")
        let cleaned = try doc.body()?.html() ?? ""

        #expect(cleaned.contains("1M-token context window"))
        #expect(cleaned.contains("OpenAI-compatible SDK"))
        #expect(cleaned.contains("api.moonshot.ai/v1/chat/completions"))
    }

    @Test @MainActor func shellveticaVideoSlotSurvivesReadabilityAndSearchLookbackDefaults() async throws {
        let shellveticaHTML = """
        <!doctype html><html lang="en"><head><title>The Shellvetica Font Operating System</title></head><body>
          <h1>The Shellvetica Font Operating System</h1>
          <p>Shellvetica is a modern, portable, Unix-like operating system that runs in a font using TrueType shaping.</p>
          <p>Unix users will feel at home with Shellvetica. It is appropriate for basic data processing and text editing.</p>
          <h2>Demo Video</h2>
          <p>Here is a video of Shellvetica running in Apple's "Pages" app.</p>
          <video src="demo.mp4?v=889323e4" controls></video>
          <h2>Using Shellvetica</h2>
          <p>For a full list of available commands, run help. Limits imposed by your text editor may cause very long sessions to run out of memory.</p>
        </body></html>
        """
        let extracted = try await ReadabilityBridge.shared.extract(html: shellveticaHTML, baseURL: URL(string: "https://eieio.games/shellvetica/")!, preserveDirectVideos: true)
        let content = try #require(extracted?.contentHTML)
        #expect(content.contains("tb-video-slot"))
        #expect(content.contains("https://eieio.games/shellvetica/demo.mp4?v=889323e4"))
        #expect(DownloadSettings().searchLookbackWindow == .last24Hours)
        #expect(SearchLookbackWindow.allTime.cutoffDate() == nil)
        #expect(SearchLookbackWindow.last24Hours.cutoffDate() != nil)
    }
}
