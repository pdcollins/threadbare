import AudioReader
import HNCore
import SwiftUI

/// Article-first detail view with silky-smooth 120Hz floating slide-out Comments across all orientations
/// and a unified article toolbar ordered: Comments → Listen → Share → Overflow Menu.
struct DuoStoryDetailView: View {
    let story: Story
    @Binding var isShowingComments: Bool
    var expectedSizeClass: UserInterfaceSizeClass?

    @Environment(AppContainer.self) var container
    @Environment(AudioReaderController.self) var audioReader
    @Environment(\.openURL) var openURL
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.isStandardCompactPhone) private var isStandardCompactPhone

    @AppStorage("commentsPaneSide") var commentsSideRaw: String = CommentsPaneSide.trailing.rawValue
    @State var containerSize: CGSize = .zero
    @State var isSwappingSide = false
    @State var swapSideTask: Task<Void, Never>?
    @State var isPortraitExpanded = false
    @State var targetCommentID: Int?
    @State var targetHighlightQuote: String?
    @GestureState var headerDragOffset: CGFloat = 0
    @GestureState var portraitDragOffset: CGFloat = 0
    @State var comments: [Comment] = []
    @State var isRefreshingComments = false
    @State var commentsRefreshTask: Task<Void, Never>?
    @State var activeDetailStoryBox = ActiveStoryIDBox(currentID: 0)
    @State var readerMode: ReaderDisplayMode = .reader
    @State var hasWebArchive = false
    @State var archive: ArchivedArticle?
    @State var storyDirectory: URL?
    @State var showThemeSheet = false
    @State var showFindBar = false
    @State var showHighlightsLibrary = false
    @State var highlightDraft: HighlightDraft?
    @State var storyHighlightQuotes: [String] = []
    @State var findController = ReaderFindController()
    @State var isBookmarked = false
    @State var isRead = true
    @State var tappedCommentURL: URL?
    @State var sharePayload: ShareSheetPayload?

    var isLandscapeWide: Bool { containerSize.width > containerSize.height && containerSize.width >= 640 }
    var effectiveHasWebArchive: Bool {
        let dir = storyDirectory ?? container.fileStore.storyDirectoryURL(for: story.id)
        if hasWebArchive || ArticleReaderView.existingWebArchiveURL(for: resolvedArchive, in: dir) != nil { return true }
        if ArticleReaderView.existingStagedRawHTMLURL(in: dir) != nil { return true }
        return !ArticleReaderView.archiveHasLocalFile(resolvedArchive, in: dir)
            && ArticleReaderView.canShowLiveWebPreview(for: story, isOnline: container.isOnline, in: dir)
    }

    var commentsSide: CommentsPaneSide {
        get { CommentsPaneSide(rawValue: commentsSideRaw) ?? .trailing }
        nonmutating set { commentsSideRaw = newValue.rawValue }
    }

    var effectiveTargetHighlightQuote: String? {
        if let local = targetHighlightQuote, !local.isEmpty { return local }
        if let pending = container.pendingNavigationTarget,
           pending.storyID == story.id,
           let quote = pending.targetHighlightQuote, !quote.isEmpty {
            return quote
        }
        return nil
    }

    var displayedCommentCount: Int { max(comments.count, story.commentCount) }
    var openDrawerAnim: Animation { .spring(response: 0.30, dampingFraction: 1.0) }
    var closeDrawerAnim: Animation { .easeIn(duration: 0.22) }

    var body: some View {
        let drawerWidth = min(430, max(320, containerSize.width * 0.45))

        ZStack(alignment: isLandscapeWide ? (commentsSide == .leading ? .leading : .trailing) : .bottom) {
            VStack(spacing: 0) {
                if showFindBar {
                    FindInPageBar(controller: findController) {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { showFindBar = false }
                    }
                    Divider()
                }
                ArticleReaderView(
                    story: story, viewMode: $readerMode, hasWebArchive: $hasWebArchive,
                    archive: $archive, storyDirectory: $storyDirectory,
                    findController: findController,
                    savedHighlightQuotes: storyHighlightQuotes,
                    targetHighlightQuote: effectiveTargetHighlightQuote,
                    onDidScrollToHighlight: {
                        targetHighlightQuote = nil
                        if container.pendingNavigationTarget?.storyID == story.id,
                           container.pendingNavigationTarget?.targetHighlightQuote != nil {
                            container.pendingNavigationTarget = nil
                        }
                    },
                    onHighlightSelection: { selectedText in
                        highlightDraft = HighlightDraft(quote: selectedText)
                    },
                    onOpenComments: { toggleComments(open: true) }
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Color.black
                .opacity((isShowingComments && !story.isExternalLinkPost) ? 0.32 : 0)
                .ignoresSafeArea()
                .allowsHitTesting(isShowingComments && !story.isExternalLinkPost)
                .onTapGesture { dismissComments() }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: isShowingComments)

            if !story.isExternalLinkPost {
                if isLandscapeWide {
                    landscapeFloatingDrawer(width: drawerWidth, containerWidth: containerSize.width)
                } else {
                    portraitFloatingDrawer(containerHeight: containerSize.height)
                }
            }
        }
        .clipped()
        .background {
            Color.clear.ignoresSafeArea(.keyboard)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { containerSize = $0 }
        }
        .sheet(isPresented: $showThemeSheet) { ReaderThemeSheet() }
        .sheet(item: $highlightDraft) { draft in
            HighlightComposerSheet(story: story, initialQuote: draft.quote, initialNote: draft.note) {
                await reloadStoryHighlights()
            }
        }
        .sheet(isPresented: $showHighlightsLibrary) {
            NavigationStack {
                HighlightsListView(
                    onSelectStory: { targetID, quote in
                        showHighlightsLibrary = false
                        container.navigateToStory(id: targetID, openComments: false, targetHighlightQuote: quote)
                    },
                    onDismiss: { showHighlightsLibrary = false }
                )
            }
        }
        .sheet(item: $tappedCommentURL) { LinkedArticleReaderSheet(url: $0) }
        .sheet(item: $sharePayload) { ActivityShareSheet(items: $0.items).presentationDetents([.medium, .large]) }
        .navigationTitle(story.domain ?? "Hacker News")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                let showModePicker = story.url != nil && readerMode != .pdf
                Picker("Mode", selection: $readerMode) {
                    Text("Reader").tag(ReaderDisplayMode.reader)
                    Text("Web").tag(ReaderDisplayMode.webArchive)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 190)
                .disabled(!effectiveHasWebArchive)
                .opacity(showModePicker ? 1 : 0)
                .allowsHitTesting(showModePicker)
                .accessibilityIdentifier("qa.reader.modePicker")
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
            activeDetailStoryBox.currentID = story.id
            sharePayload = nil; showFindBar = false; findController.clear()
            if story.isExternalLinkPost { isShowingComments = false }
            applyPendingNavigationIfMatching()
            await reloadStoryFlagsAndHighlights()
            if !story.isExternalLinkPost {
                await loadAndCacheCommentsOfflineFirst()
            } else {
                comments = []
            }
        }
        .onChange(of: container.libraryRevision) { _, _ in
            reloadCachedCommentsIfNewer()
            Task { await reloadStoryFlagsAndHighlights() }
        }
        .onChange(of: archive?.storyID) { _, _ in reloadCachedCommentsIfNewer() }
        .onChange(of: container.pendingNavigationTarget) { _, _ in applyPendingNavigationIfMatching() }
        .onAppear {
            activeDetailStoryBox.currentID = story.id
            syncInitialReaderMode()
            applyPendingNavigationIfMatching()
        }
        .onChange(of: story.id) { _, newID in
            activeDetailStoryBox.currentID = newID
            commentsRefreshTask?.cancel(); isRefreshingComments = false; sharePayload = nil
            swapSideTask?.cancel(); swapSideTask = nil; isSwappingSide = false
            showFindBar = false; findController.clear()
            isPortraitExpanded = false
            targetCommentID = nil
            targetHighlightQuote = nil
            syncInitialReaderMode()
            applyPendingNavigationIfMatching()
            comments = container.repository.fetchCommentsSync(for: story.id)
        }
        .onDisappear {
            swapSideTask?.cancel(); swapSideTask = nil; isSwappingSide = false
        }
    }
}

private extension DuoStoryDetailView {
    func syncInitialReaderMode() {
        let dir = container.fileStore.storyDirectoryURL(for: story.id)
        let cached = container.repository.fetchArchiveSync(storyID: story.id)
        archive = cached; storyDirectory = dir
        let hasValidWeb = ArticleReaderView.existingWebArchiveURL(for: cached, in: dir) != nil
        if effectiveTargetHighlightQuote != nil {
            hasWebArchive = hasValidWeb || ArticleReaderView.canShowLiveWebPreview(for: story, isOnline: container.isOnline, in: dir)
            readerMode = .reader
            return
        }
        if ArticleReaderView.archiveHasLocalFile(cached, in: dir) {
            hasWebArchive = hasValidWeb
            readerMode = cached?.pdfPath != nil ? .pdf : ((cached?.readerHTMLPath == nil && hasValidWeb) ? .webArchive : .reader)
        } else if ArticleReaderView.canShowLiveWebPreview(for: story, isOnline: container.isOnline, in: dir) {
            hasWebArchive = true; readerMode = .webArchive
        } else { hasWebArchive = false; readerMode = .reader }
    }

    func landscapeFloatingDrawer(width: CGFloat, containerWidth: CGFloat) -> some View {
        let trailingClearance: CGFloat = commentsSide == .trailing ? 72 : 12
        let leadingClearance: CGFloat = 12
        let hiddenOffset: CGFloat = commentsSide == .leading ? -(width + leadingClearance + 100) : (width + trailingClearance + 100)
        let effectiveWidth = min(width, max(280, containerWidth - leadingClearance - trailingClearance))
        let drawerAnim = isShowingComments ? openDrawerAnim : closeDrawerAnim

        return CommentTreeView(
            story: story, comments: comments, canSwapSide: true, commentsSide: commentsSide,
            isRefreshing: isRefreshingComments, highlightedCommentID: targetCommentID,
            onRefresh: { triggerManualCommentsRefresh() }, onListenNow: { listenToCommentsNow() },
            onAddToQueue: { enqueueCommentsForListening() },
            onListenFromComment: { listenToComments(startingAt: $0) },
            onSaveCommentHighlight: { quote, note in highlightDraft = HighlightDraft(quote: quote, note: note) },
            onShareCommentPermalink: { sharePayload = ShareSheetPayload(items: [$0]) },
            onOpenExternalURL: { tappedCommentURL = $0 },
            onSwapSide: { swapCommentsSide() },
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

    func portraitFloatingDrawer(containerHeight: CGFloat) -> some View {
        let targetHeight = max(420, containerHeight) * (isPortraitExpanded ? 0.90 : 0.72)
        let drawerAnim = isShowingComments ? openDrawerAnim : closeDrawerAnim
        let shape = UnevenRoundedRectangle(topLeadingRadius: 24, bottomLeadingRadius: 0, bottomTrailingRadius: 0, topTrailingRadius: 24, style: .continuous)

        return VStack(spacing: 0) {
            Capsule().fill(Color.secondary.opacity(0.45)).frame(width: 38, height: 5).padding(.top, 9).padding(.bottom, 2)
            CommentTreeView(
                story: story, comments: comments, canSwapSide: false, commentsSide: commentsSide,
                isRefreshing: isRefreshingComments, highlightedCommentID: targetCommentID,
                onRefresh: { triggerManualCommentsRefresh() }, onListenNow: { listenToCommentsNow() },
                onAddToQueue: { enqueueCommentsForListening() },
                onListenFromComment: { listenToComments(startingAt: $0) },
                onSaveCommentHighlight: { quote, note in highlightDraft = HighlightDraft(quote: quote, note: note) },
                onShareCommentPermalink: { sharePayload = ShareSheetPayload(items: [$0]) },
                onOpenExternalURL: { tappedCommentURL = $0 },
                onSwapSide: nil,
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

    var portraitDragGesture: some Gesture {
        DragGesture(minimumDistance: 10)
            .updating($portraitDragOffset) { value, state, _ in state = value.translation.height }
            .onEnded { value in
                let delta = value.translation.height
                if delta > 90 || value.predictedEndTranslation.height > 180 { dismissComments() } else if delta < -55 { isPortraitExpanded = true } else if delta > 45 && isPortraitExpanded { isPortraitExpanded = false }
            }
    }

    var headerSwipeDismissGesture: some Gesture {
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
