import AudioReader
import ExportKit
import HNCore
import SwiftUI

extension DuoStoryDetailView {
    @ToolbarContentBuilder
    var standardPhoneArticleBottomToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .bottomBar) {
            if !story.isExternalLinkPost {
                commentsToggleControl; Spacer()
            }
            listenToolbarButton; Spacer(); shareToolbarMenu; Spacer()
            Menu {
                if story.url != nil, readerMode != .pdf {
                    Button { readerMode = readerMode == .reader ? .webArchive : .reader } label: {
                        Label(readerMode == .reader ? "Switch to Web View" : "Switch to Reader View",
                              systemImage: readerMode == .reader ? "globe" : "doc.plaintext")
                    }.disabled(!effectiveHasWebArchive)
                    Divider()
                }
                secondaryArticleMenuItems
            } label: { Label("More", systemImage: "ellipsis.circle") }
            .accessibilityIdentifier("qa.article.toolbar.more")
        }
    }

    @ToolbarContentBuilder
    var primaryArticleToolbarItems: some ToolbarContent {
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            ToolbarItemGroup(placement: .primaryAction) {
                if !story.isExternalLinkPost { commentsToggleControl }
                listenToolbarButton
                shareToolbarMenu
            }
            .visibilityPriority(.high)
        } else {
            ToolbarItemGroup(placement: .primaryAction) {
                if !story.isExternalLinkPost { commentsToggleControl }
                listenToolbarButton
                shareToolbarMenu
            }
        }
        #else
        ToolbarItemGroup(placement: .primaryAction) {
            if !story.isExternalLinkPost { commentsToggleControl }
            listenToolbarButton
            shareToolbarMenu
        }
        #endif
    }

    var commentsToggleControl: some View {
        Button { toggleComments(open: !isShowingComments) } label: {
            Label(isShowingComments ? "Hide Comments" : "Comments (\(displayedCommentCount))",
                  systemImage: isShowingComments ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
        }
        .contextMenu {
            if isLandscapeWide {
                Button { openComments(on: .leading) } label: { Label("Open Comments on Left", systemImage: "sidebar.left") }
                Button { openComments(on: .trailing) } label: { Label("Open Comments on Right", systemImage: "sidebar.right") }
            }
        }
        .accessibilityIdentifier("qa.article.toolbar.comments")
    }

    var resolvedArchive: ArchivedArticle? {
        if let archive, archive.storyID == story.id { return archive }
        return container.repository.fetchArchiveSync(storyID: story.id)
    }

    var listenToolbarButton: some View {
        Menu {
            if audioReader.hasLoadedContent && !audioReader.isPlayerVisible {
                Button { audioReader.togglePlayerVisibility() } label: { Label("Show Audio Player", systemImage: "waveform") }
                Divider()
            }
            Button { container.startListening(to: story) } label: { Label("Listen Now", systemImage: "play.circle") }
            Button { container.enqueueForListening(story) } label: { Label("Add to Queue", systemImage: "text.badge.plus") }
        } label: { Label("Listen", systemImage: audioReader.isPlaying ? "waveform" : "headphones") }
        .accessibilityIdentifier("qa.article.toolbar.listen")
    }

    var shareToolbarMenu: some View {
        ArticleShareMenu(
            story: story,
            onShareArticleLink: { sharePayload = ShareSheetPayload(items: [$0]) },
            onShareHNLink: { sharePayload = ShareSheetPayload(items: [story.hackerNewsWebURL]) },
            onExportAsBook: { Task { await exportAsBook() } },
            onExportMarkdown: { Task { await exportMarkdown() } }
        )
        .accessibilityIdentifier("qa.article.toolbar.share")
    }

    @ViewBuilder
    var secondaryArticleMenuItems: some View {
        Button { Task { await toggleStoryBookmark() } } label: {
            Label(isBookmarked ? "Remove Bookmark" : "Bookmark", systemImage: isBookmarked ? "bookmark.fill" : "bookmark")
        }
        Button { Task { await toggleStoryReadState() } } label: {
            Label(isRead ? "Mark as Unread" : "Mark as Read", systemImage: isRead ? "envelope.badge" : "envelope.open")
        }
        Divider()
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { showFindBar.toggle() }
            if !showFindBar { findController.clear() }
        } label: {
            Label(showFindBar ? "Hide Find in Page" : "Find in Page", systemImage: "magnifyingglass")
        }
        Button { showThemeSheet = true } label: { Label("Typography & Theme", systemImage: "textformat.size") }
        Button {
            Task {
                let selected = await findController.fetchSelectedText()
                highlightDraft = HighlightDraft(quote: selected)
            }
        } label: { Label("Highlight", systemImage: "highlighter") }
        Button { showHighlightsLibrary = true } label: { Label("All Highlights & Notes", systemImage: "list.bullet.rectangle") }
        Divider()
        if let articleURL = story.url {
            Button { openURL(articleURL) } label: { Label("Open Link in Browser", systemImage: "safari") }
        }
        if !story.isExternalLinkPost {
            Button { openURL(story.hackerNewsWebURL) } label: { Label("Open Hacker News in Browser", systemImage: "arrow.up.right.square") }
        }
    }

    func exportAsBook() async {
        let activeArch = resolvedArchive
        let dir = storyDirectory ?? container.fileStore.storyDirectoryURL(for: story.id)
        if let pdfPath = activeArch?.pdfPath { sharePayload = ShareSheetPayload(items: [dir.appendingPathComponent(pdfPath)]); return }
        let html = activeArch?.readerHTMLPath.flatMap { try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }
            ?? story.textHTML ?? "<p>Offline article</p>"
        if let epubURL = try? EPUBBuilder().buildEPUB(story: story, articleHTML: html, comments: comments, mediaDirectory: dir, outputDirectory: FileManager.default.temporaryDirectory) {
            sharePayload = ShareSheetPayload(items: [epubURL])
        }
    }

    func exportMarkdown() async {
        let storyHighlights = (try? await container.repository.fetchHighlights(storyID: story.id)) ?? []
        let markdown = MarkdownExporter().exportNotes(story: story, highlights: storyHighlights)
        sharePayload = ShareSheetPayload(items: [markdown])
    }

    func dismissComments() {
        swapSideTask?.cancel()
        swapSideTask = nil
        isSwappingSide = false
        toggleComments(open: false)
    }

    func toggleComments(open: Bool) {
        if !open { isPortraitExpanded = false }
        if reduceMotion { isShowingComments = open } else {
            withAnimation(open ? openDrawerAnim : closeDrawerAnim) { isShowingComments = open }
        }
    }

    func swapCommentsSide() {
        guard !isSwappingSide else { return }
        if reduceMotion { commentsSide = commentsSide.toggled; return }
        isSwappingSide = true
        let originStoryID = story.id
        withAnimation(.easeIn(duration: 0.16)) { isShowingComments = false }
        swapSideTask?.cancel()
        swapSideTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(175))
            defer {
                isSwappingSide = false
                swapSideTask = nil
            }
            guard !Task.isCancelled, story.id == originStoryID else { return }
            var noAnimation = Transaction()
            noAnimation.disablesAnimations = true
            withTransaction(noAnimation) { commentsSide = commentsSide.toggled }
            withAnimation(openDrawerAnim) { isShowingComments = true }
        }
    }

    func openComments(on side: CommentsPaneSide) {
        if isShowingComments && commentsSide != side { swapCommentsSide(); return }
        var noAnimation = Transaction()
        noAnimation.disablesAnimations = true
        withTransaction(noAnimation) { commentsSide = side }
        toggleComments(open: true)
    }

    func listenToCommentsNow() {
        let dir = storyDirectory ?? container.fileStore.storyDirectoryURL(for: story.id)
        audioReader.playCommentsNow(storyID: story.id, storyTitle: story.title, storyAuthor: story.author, comments: comments, sourceDomain: story.domain, artworkDirectory: dir)
    }

    func enqueueCommentsForListening() {
        let dir = storyDirectory ?? container.fileStore.storyDirectoryURL(for: story.id)
        audioReader.enqueueComments(storyID: story.id, storyTitle: story.title, storyAuthor: story.author, comments: comments, sourceDomain: story.domain, artworkDirectory: dir)
    }

    func listenToComments(startingAt commentID: Int) {
        let dir = storyDirectory ?? container.fileStore.storyDirectoryURL(for: story.id)
        audioReader.playCommentsFrom(
            commentID: commentID, storyID: story.id, storyTitle: story.title,
            storyAuthor: story.author, comments: comments, sourceDomain: story.domain, artworkDirectory: dir
        )
    }

    func reloadStoryFlagsAndHighlights() async {
        if let fresh = try? await container.repository.fetchStory(id: story.id) {
            isBookmarked = fresh.isBookmarked
            isRead = fresh.isRead
        } else {
            isBookmarked = story.isBookmarked
            isRead = story.isRead
        }
        await reloadStoryHighlights()
    }

    func reloadStoryHighlights() async {
        let items = (try? await container.repository.fetchHighlights(storyID: story.id)) ?? []
        storyHighlightQuotes = items.map(\.quotedText)
    }

    func toggleStoryBookmark() async {
        try? await container.repository.ensureStoryExists(story)
        if let updated = try? await container.repository.toggleBookmark(storyID: story.id) {
            isBookmarked = updated
            container.recordBookmarkChange(storyIDs: [story.id], isBookmarked: updated)
            container.notifyLibraryChanged()
            container.scheduleAutoCloudSync()
        }
    }

    func toggleStoryReadState() async {
        let next = !isRead
        try? await container.repository.ensureStoryExists(story)
        try? await container.repository.markRead(storyID: story.id, isRead: next)
        if !next {
            ReaderWebViewPool.shared.invalidate(for: story.id)
        }
        isRead = next
        container.recordReadChange(storyIDs: [story.id], isRead: next)
        container.notifyLibraryChanged()
        container.scheduleAutoCloudSync()
    }

    func applyPendingNavigationIfMatching() {
        guard let target = container.pendingNavigationTarget, target.storyID == story.id else { return }
        container.pendingNavigationTarget = nil
        targetCommentID = target.targetCommentID
        if let quote = target.targetHighlightQuote, !quote.isEmpty {
            readerMode = .reader
            targetHighlightQuote = quote
        }
        toggleComments(open: target.openComments)
    }

    func loadAndCacheCommentsOfflineFirst() async {
        comments = (try? await container.repository.fetchComments(for: story.id)) ?? []
        if container.isOnline && !container.isQAFixtureMode { triggerManualCommentsRefresh() }
    }

    func reloadCachedCommentsIfNewer() {
        let cached = container.repository.fetchCommentsSync(for: story.id)
        if !cached.isEmpty && (comments.isEmpty || cached.count != comments.count) {
            comments = cached
        }
    }

    func triggerManualCommentsRefresh() {
        guard container.isOnline else { return }
        commentsRefreshTask?.cancel()
        let targetStoryID = story.id
        let activeBox = activeDetailStoryBox
        activeBox.currentID = targetStoryID
        isRefreshingComments = true
        commentsRefreshTask = Task {
            defer {
                if activeBox.currentID == targetStoryID {
                    isRefreshingComments = false
                }
            }
            if let fresh = try? await container.algolia.fetchCommentTree(storyID: targetStoryID, maxComments: container.downloadSettings.maxCommentsPerStory), !fresh.isEmpty {
                guard !Task.isCancelled else { return }
                if activeBox.currentID == targetStoryID { comments = fresh }
                try? await container.repository.ensureStoryExists(story)
                try? await container.repository.saveComments(fresh, for: targetStoryID)
            } else {
                let cached = (try? await container.repository.fetchComments(for: targetStoryID)) ?? []
                if activeBox.currentID == targetStoryID && !cached.isEmpty { comments = cached }
            }
        }
    }
}
