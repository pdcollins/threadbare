import AudioReader
import ExportKit
import HNCore
import SwiftUI

/// Article-first detail view with silky-smooth 120Hz floating slide-out Comments across all orientations
/// and a unified article toolbar ordered: Comments → Listen → Share → Overflow Menu.
struct DuoStoryDetailView: View {
    let story: Story
    @Binding var isShowingComments: Bool
    var expectedSizeClass: UserInterfaceSizeClass?

    @Environment(AppContainer.self) private var container
    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.isStandardCompactPhone) private var isStandardCompactPhone

    @AppStorage("commentsPaneSide") private var commentsSideRaw: String = CommentsPaneSide.trailing.rawValue
    @State private var containerSize: CGSize = .zero
    @State private var isSwappingSide = false
    @State private var isPortraitExpanded = false
    @State private var targetCommentID: Int?
    @GestureState private var headerDragOffset: CGFloat = 0
    @GestureState private var portraitDragOffset: CGFloat = 0
    @State private var comments: [Comment] = []
    @State private var isRefreshingComments = false
    @State private var commentsRefreshTask: Task<Void, Never>?
    @State private var readerMode: ReaderDisplayMode = .reader
    @State private var hasWebArchive = false
    @State private var archive: ArchivedArticle?
    @State private var storyDirectory: URL?
    @State private var showThemeSheet = false
    @State private var showHighlightSheet = false
    @State private var sharePayload: ShareSheetPayload?

    private var isLandscapeWide: Bool { containerSize.width > containerSize.height && containerSize.width >= 640 }
    private var effectiveHasWebArchive: Bool {
        let dir = storyDirectory ?? container.fileStore.storyDirectoryURL(for: story.id)
        if hasWebArchive || ArticleReaderView.existingWebArchiveURL(for: resolvedArchive, in: dir) != nil { return true }
        return !ArticleReaderView.archiveHasLocalFile(resolvedArchive, in: dir)
            && ArticleReaderView.canShowLiveWebPreview(for: story, isOnline: container.isOnline)
    }

    private var commentsSide: CommentsPaneSide {
        get { CommentsPaneSide(rawValue: commentsSideRaw) ?? .trailing }
        nonmutating set { commentsSideRaw = newValue.rawValue }
    }

    private var displayedCommentCount: Int { max(comments.count, story.commentCount) }
    private var openDrawerAnim: Animation { .spring(response: 0.30, dampingFraction: 1.0) }
    private var closeDrawerAnim: Animation { .easeIn(duration: 0.22) }

    var body: some View {
        let drawerWidth = min(430, max(320, containerSize.width * 0.45))

        ZStack(alignment: isLandscapeWide ? (commentsSide == .leading ? .leading : .trailing) : .bottom) {
            ArticleReaderView(
                story: story, viewMode: $readerMode, hasWebArchive: $hasWebArchive,
                archive: $archive, storyDirectory: $storyDirectory,
                onOpenComments: { toggleComments(open: true) }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Color.black
                .opacity(isShowingComments ? 0.32 : 0)
                .ignoresSafeArea()
                .allowsHitTesting(isShowingComments)
                .onTapGesture { dismissComments() }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: isShowingComments)

            if isLandscapeWide {
                landscapeFloatingDrawer(width: drawerWidth, containerWidth: containerSize.width)
            } else {
                portraitFloatingDrawer(containerHeight: containerSize.height)
            }
        }
        .clipped()
        .background {
            Color.clear.ignoresSafeArea(.keyboard)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { containerSize = $0 }
        }
        .sheet(isPresented: $showThemeSheet) { ReaderThemeSheet() }
        .sheet(isPresented: $showHighlightSheet) { HighlightComposerSheet(storyID: story.id) {} }
        .sheet(item: $sharePayload) { ActivityShareSheet(items: $0.items).presentationDetents([.medium, .large]) }
        .navigationTitle(story.domain ?? "Hacker News")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Mode", selection: $readerMode) {
                    Text("Reader").tag(ReaderDisplayMode.reader)
                    Text("Web").tag(ReaderDisplayMode.webArchive)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 190)
                .disabled(!effectiveHasWebArchive)
                .opacity(story.url != nil ? 1 : 0)
                .allowsHitTesting(story.url != nil)
            }
            if isStandardCompactPhone {
                standardPhoneArticleBottomToolbar
            } else {
                primaryArticleToolbarItems
                ToolbarItemGroup(placement: .secondaryAction) {
                    secondaryArticleMenuItems
                }
            }
        }
        .userActivity("\(Bundle.main.bundleIdentifier ?? "com.example.threadbare").viewStory") { activity in
            activity.title = story.title
            activity.webpageURL = story.url ?? story.hackerNewsWebURL
            activity.userInfo = ["storyID": story.id]
            activity.isEligibleForHandoff = true
        }
        .task(id: story.id) {
            sharePayload = nil
            applyPendingNavigationIfMatching()
            await loadAndCacheCommentsOfflineFirst()
        }
        .onChange(of: container.libraryRevision) { _, _ in reloadCachedCommentsIfNewer() }
        .onChange(of: archive?.storyID) { _, _ in reloadCachedCommentsIfNewer() }
        .onChange(of: container.pendingNavigationTarget) { _, _ in applyPendingNavigationIfMatching() }
        .onAppear { syncInitialReaderMode() }
        .onChange(of: story.id) { _, _ in
            commentsRefreshTask?.cancel(); isRefreshingComments = false; sharePayload = nil
            syncInitialReaderMode()
            comments = container.repository.fetchCommentsSync(for: story.id)
        }
    }

    private func syncInitialReaderMode() {
        let dir = container.fileStore.storyDirectoryURL(for: story.id)
        let cached = container.repository.fetchArchiveSync(storyID: story.id)
        archive = cached; storyDirectory = dir
        let hasValidWeb = ArticleReaderView.existingWebArchiveURL(for: cached, in: dir) != nil
        if ArticleReaderView.archiveHasLocalFile(cached, in: dir) {
            hasWebArchive = hasValidWeb
            readerMode = cached?.pdfPath != nil ? .pdf : ((cached?.readerHTMLPath == nil && hasValidWeb) ? .webArchive : .reader)
        } else if ArticleReaderView.canShowLiveWebPreview(for: story, isOnline: container.isOnline) {
            hasWebArchive = true; readerMode = .webArchive
        } else { hasWebArchive = false; readerMode = .reader }
    }

    private func landscapeFloatingDrawer(width: CGFloat, containerWidth: CGFloat) -> some View {
        let trailingClearance: CGFloat = commentsSide == .trailing ? 72 : 12
        let leadingClearance: CGFloat = 12
        let hiddenOffset: CGFloat = commentsSide == .leading ? -(width + leadingClearance + 100) : (width + trailingClearance + 100)
        let effectiveWidth = min(width, max(280, containerWidth - leadingClearance - trailingClearance))
        let drawerAnim = isShowingComments ? openDrawerAnim : closeDrawerAnim

        return CommentTreeView(
            story: story, comments: comments, canSwapSide: true, commentsSide: commentsSide,
            isRefreshing: isRefreshingComments, highlightedCommentID: targetCommentID,
            onRefresh: { triggerManualCommentsRefresh() }, onListenNow: { listenToCommentsNow() },
            onAddToQueue: { enqueueCommentsForListening() }, onSwapSide: { swapCommentsSide() },
            onClose: { dismissComments() }, headerDragGesture: AnyGesture(headerSwipeDismissGesture.map { _ in () })
        )
        .frame(width: effectiveWidth).background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
        .shadow(color: .black.opacity(isShowingComments ? 0.38 : 0), radius: 22, x: 0, y: 8)
        .padding(.vertical, 10)
        .padding(.leading, commentsSide == .leading ? leadingClearance : 0)
        .padding(.trailing, commentsSide == .trailing ? trailingClearance : 0)
        .offset(x: isShowingComments ? headerDragOffset : hiddenOffset)
        .allowsHitTesting(isShowingComments).accessibilityHidden(!isShowingComments)
        .animation(reduceMotion ? nil : drawerAnim, value: isShowingComments)
        .animation(reduceMotion ? nil : .interactiveSpring(), value: headerDragOffset)
    }

    private func portraitFloatingDrawer(containerHeight: CGFloat) -> some View {
        let targetHeight = max(420, containerHeight) * (isPortraitExpanded ? 0.90 : 0.72)
        let drawerAnim = isShowingComments ? openDrawerAnim : closeDrawerAnim
        let shape = UnevenRoundedRectangle(topLeadingRadius: 24, bottomLeadingRadius: 0, bottomTrailingRadius: 0, topTrailingRadius: 24, style: .continuous)

        return VStack(spacing: 0) {
            Capsule().fill(Color.secondary.opacity(0.45)).frame(width: 38, height: 5).padding(.top, 9).padding(.bottom, 2)
            CommentTreeView(
                story: story, comments: comments, canSwapSide: false, commentsSide: commentsSide,
                isRefreshing: isRefreshingComments, highlightedCommentID: targetCommentID,
                onRefresh: { triggerManualCommentsRefresh() }, onListenNow: { listenToCommentsNow() },
                onAddToQueue: { enqueueCommentsForListening() }, onSwapSide: nil,
                onClose: { dismissComments() }, headerDragGesture: AnyGesture(portraitDragGesture.map { _ in () })
            )
        }
        .frame(maxWidth: .infinity).frame(height: targetHeight)
        .background(Color(.secondarySystemBackground)).clipShape(shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
        .shadow(color: .black.opacity(isShowingComments ? 0.36 : 0), radius: 20, x: 0, y: -4)
        .offset(y: isShowingComments ? max(-40, portraitDragOffset) : targetHeight + 120)
        .allowsHitTesting(isShowingComments).accessibilityHidden(!isShowingComments)
        .animation(reduceMotion ? nil : drawerAnim, value: isShowingComments)
        .animation(reduceMotion ? nil : openDrawerAnim, value: isPortraitExpanded)
        .animation(reduceMotion ? nil : .interactiveSpring(), value: portraitDragOffset)
    }

    private var portraitDragGesture: some Gesture {
        DragGesture(minimumDistance: 10)
            .updating($portraitDragOffset) { value, state, _ in state = value.translation.height }
            .onEnded { value in
                let delta = value.translation.height
                if delta > 90 || value.predictedEndTranslation.height > 180 { dismissComments() } else if delta < -55 { isPortraitExpanded = true } else if delta > 45 && isPortraitExpanded { isPortraitExpanded = false }
            }
    }

    private var headerSwipeDismissGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .updating($headerDragOffset) { value, state, _ in
                let delta = value.translation.width
                if (commentsSide == .leading && delta < 0) || (commentsSide == .trailing && delta > 0) { state = delta }
            }
            .onEnded { value in
                let delta = value.translation.width; let predicted = value.predictedEndTranslation.width
                let shouldDismiss = (commentsSide == .leading && (delta < -80 || predicted < -140)) || (commentsSide == .trailing && (delta > 80 || predicted > 140))
                if shouldDismiss { dismissComments() }
            }
    }
}

private extension DuoStoryDetailView {
    @ToolbarContentBuilder
    var standardPhoneArticleBottomToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .bottomBar) {
            commentsToggleControl; Spacer(); listenToolbarButton; Spacer(); shareToolbarMenu; Spacer()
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
        }
    }

    @ToolbarContentBuilder
    var primaryArticleToolbarItems: some ToolbarContent {
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            ToolbarItemGroup(placement: .primaryAction) { commentsToggleControl; listenToolbarButton; shareToolbarMenu }
                .visibilityPriority(.high)
        } else {
            ToolbarItemGroup(placement: .primaryAction) { commentsToggleControl; listenToolbarButton; shareToolbarMenu }
        }
        #else
        ToolbarItemGroup(placement: .primaryAction) { commentsToggleControl; listenToolbarButton; shareToolbarMenu }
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
    }

    var shareToolbarMenu: some View {
        ArticleShareMenu(
            story: story,
            onShareArticleLink: { sharePayload = ShareSheetPayload(items: [$0]) },
            onShareHNLink: { sharePayload = ShareSheetPayload(items: [story.hackerNewsWebURL]) },
            onExportAsBook: { Task { await exportAsBook() } },
            onExportMarkdown: { Task { await exportMarkdown() } }
        )
    }

    @ViewBuilder
    var secondaryArticleMenuItems: some View {
        Button { showThemeSheet = true } label: { Label("Typography & Theme", systemImage: "textformat.size") }
        Button { showHighlightSheet = true } label: { Label("Highlight", systemImage: "highlighter") }
        Divider()
        if let articleURL = story.url {
            Button { openURL(articleURL) } label: { Label("Open Link in Browser", systemImage: "safari") }
        }
        Button { openURL(story.hackerNewsWebURL) } label: { Label("Open Hacker News in Browser", systemImage: "arrow.up.right.square") }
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

    func dismissComments() { toggleComments(open: false) }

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
        withAnimation(.easeIn(duration: 0.16)) { isShowingComments = false }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(175))
            var noAnimation = Transaction()
            noAnimation.disablesAnimations = true
            withTransaction(noAnimation) { commentsSide = commentsSide.toggled }
            withAnimation(openDrawerAnim) { isShowingComments = true }
            isSwappingSide = false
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

    func applyPendingNavigationIfMatching() {
        guard let target = container.pendingNavigationTarget, target.storyID == story.id else { return }
        container.pendingNavigationTarget = nil
        targetCommentID = target.targetCommentID
        toggleComments(open: target.openComments)
    }

    func loadAndCacheCommentsOfflineFirst() async {
        comments = (try? await container.repository.fetchComments(for: story.id)) ?? []
        if container.isOnline { triggerManualCommentsRefresh() }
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
        isRefreshingComments = true
        commentsRefreshTask = Task {
            defer { if story.id == targetStoryID { isRefreshingComments = false } }
            if let fresh = try? await container.algolia.fetchCommentTree(storyID: targetStoryID, maxComments: container.downloadSettings.maxCommentsPerStory), !fresh.isEmpty {
                guard !Task.isCancelled else { return }
                if story.id == targetStoryID { comments = fresh }
                try? await container.repository.ensureStoryExists(story)
                try? await container.repository.saveComments(fresh, for: targetStoryID)
            } else {
                let cached = (try? await container.repository.fetchComments(for: targetStoryID)) ?? []
                if story.id == targetStoryID && !cached.isEmpty { comments = cached }
            }
        }
    }
}
