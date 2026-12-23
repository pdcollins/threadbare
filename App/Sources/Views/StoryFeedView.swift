import ArticleArchiver
import AudioReader
import HNCore
import SwiftUI
import UIKit

struct StoryFeedView: View {
    @Binding var selectedFeed: FeedType
    @Binding var selectedStory: Story?

    @Environment(AppContainer.self) private var container
    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.openURL) private var openURL
    @State private var stories: [Story] = []
    @State private var readingMinutesByStoryID: [Int: Int] = [:]
    @State private var searchText = ""
    @State private var searchTask: Task<Void, Never>?
    @State private var filterMode: FeedFilter = .all
    @State private var isRefreshing = false

    enum FeedFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case offlineOnly = "Offline"
        case bookmarked = "Saved"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Filter", selection: $filterMode) {
                ForEach(FeedFilter.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if let progress = container.activeSyncProgress {
                activeSyncBanner(progress)
            }

            List(stories, selection: $selectedStory) { story in
                NavigationLink(value: story) {
                    StoryRowView(
                        story: story,
                        readingMinutes: readingMinutesByStoryID[story.id],
                        downloadProgress: container.storyDownloadProgress[story.id]
                            ?? (story.offlineStatus == .downloading ? 0.25 : nil),
                        onQuickDownload: {
                            Task { await container.archiveStoryImmediately(story) }
                        }
                    )
                }
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 14))
                .listRowBackground(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(selectedStory?.id == story.id ? Color(.secondarySystemFill) : Color.clear)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                )
                .contextMenu { storyContextMenu(for: story) }
                .swipeActions(edge: .trailing) {
                    Button {
                        Task { await container.archiveStoryImmediately(story) }
                    } label: {
                        Label("Save Offline", systemImage: "arrow.down.circle")
                    }
                    .tint(.blue)
                }
                .swipeActions(edge: .leading) {
                    Button {
                        Task { await toggleBookmark(story) }
                    } label: {
                        Label(
                            story.isBookmarked ? "Unsave" : "Bookmark",
                            systemImage: story.isBookmarked ? "bookmark.slash" : "bookmark"
                        )
                    }
                    .tint(.orange)
                }
                .accessibilityAction(named: "Save for Offline Reading") {
                    Task { await container.archiveStoryImmediately(story) }
                }
                .accessibilityAction(named: story.isBookmarked ? "Remove Bookmark" : "Bookmark Story") {
                    Task { await toggleBookmark(story) }
                }
                .accessibilityAction(named: "Listen Offline") {
                    Task { await listenToStory(story) }
                }
            }
            .listStyle(.plain)
            .refreshable {
                await refreshFromNetwork()
            }
        }
        .navigationTitle(selectedFeed.displayName)
        .searchable(text: $searchText, prompt: "Search Offline & HN")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Picker("Feed", selection: $selectedFeed) {
                        ForEach(FeedType.allCases) { feed in
                            Text(feed.displayName).tag(feed)
                        }
                    }
                } label: {
                    Label(selectedFeed.displayName, systemImage: "line.3.horizontal.decrease.circle")
                }
            }
        }
        .task(id: selectedFeed) {
            await reloadLocal()
            await refreshFromNetwork()
        }
        .onChange(of: filterMode) { _, _ in
            Task { await reloadLocal() }
        }
        .onChange(of: container.libraryRevision) { _, _ in
            if searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                Task { await reloadLocal() }
            }
        }
        .onChange(of: searchText) { _, newValue in
            performSearch(query: newValue)
        }
    }

    private func activeSyncBanner(_ progress: SyncProgress) -> some View {
        let isOfflineProcessing = progress.phase == .processing
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: isOfflineProcessing ? "checkmark.icloud.fill" : "arrow.down.circle.fill")
                    .font(.caption)
                    .foregroundStyle(isOfflineProcessing ? .green : .orange)
                Text(isOfflineProcessing
                    ? "Offline Ready · Processing \(progress.completed)/\(progress.total)"
                    : "Downloading \(progress.completed)/\(progress.total)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                Text(progress.currentTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Cancel") { container.cancelFlightPackDownload() }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
                    .foregroundStyle(.orange)
            }
            ProgressView(value: Double(progress.completed), total: Double(max(1, progress.total)))
                .tint(isOfflineProcessing ? .green : .orange)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground))
    }

    @ViewBuilder
    private func storyContextMenu(for story: Story) -> some View {
        let shareURL = story.url ?? story.hackerNewsWebURL
        Button { Task { await container.archiveStoryImmediately(story, force: true) } } label: {
            Label(story.offlineStatus.isAvailableOffline ? "Re-download Offline" : "Download for Offline", systemImage: "arrow.down.circle")
        }
        Button { Task { await toggleBookmark(story) } } label: {
            Label(story.isBookmarked ? "Remove Bookmark" : "Bookmark", systemImage: story.isBookmarked ? "bookmark.slash" : "bookmark")
        }
        Button { Task { await listenToStory(story) } } label: {
            Label("Listen Offline", systemImage: "headphones")
        }
        Divider()
        ShareLink(item: shareURL) { Label("Share Link", systemImage: "square.and.arrow.up") }
        Button { UIPasteboard.general.url = shareURL } label: { Label("Copy Link", systemImage: "doc.on.doc") }
        if let articleURL = story.url {
            Button { openURL(articleURL) } label: { Label("Open in Safari", systemImage: "safari") }
        }
        Button { openURL(story.hackerNewsWebURL) } label: { Label("Open on Hacker News", systemImage: "arrow.up.right.square") }
        if let domain = story.domain, !domain.isEmpty {
            Divider()
            Button(role: .destructive) { muteDomain(domain) } label: { Label("Mute \(domain)", systemImage: "eye.slash") }
        }
    }

    private func muteDomain(_ domain: String) {
        let clean = domain.lowercased()
        if !container.downloadSettings.mutedDomains.contains(clean) {
            container.downloadSettings.mutedDomains.append(clean)
            container.notifyLibraryChanged()
        }
    }

    private func performSearch(query: String) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            Task { await reloadLocal() }
            return
        }

        searchTask = Task {
            let offlineMatches = (try? await container.repository.searchOfflineStories(query: trimmed)) ?? []
            guard !Task.isCancelled else { return }
            stories = offlineMatches
            await loadReadingMinutes(for: offlineMatches)

            guard filterMode != .offlineOnly else { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            if let onlineMatches = try? await container.algolia.searchStories(query: trimmed) {
                guard !Task.isCancelled else { return }
                let existingIDs = Set(offlineMatches.map(\.id))
                let merged = offlineMatches + onlineMatches.filter { !existingIDs.contains($0.id) }
                stories = merged
                await loadReadingMinutes(for: merged)
            }
        }
    }

    private func toggleBookmark(_ story: Story) async {
        _ = try? await container.repository.toggleBookmark(storyID: story.id)
        await reloadLocal()
    }

    private func listenToStory(_ story: Story) async {
        let archive = try? await container.repository.fetchArchive(storyID: story.id)
        let text = archive?.plainText ?? story.textHTML ?? story.title
        audioReader.play(storyTitle: story.title, plainText: text)
    }

    private func reloadLocal() async {
        let fetched = (try? await container.repository.fetchStories(
            feed: filterMode == .bookmarked ? nil : selectedFeed,
            onlyOfflineReady: filterMode == .offlineOnly,
            onlyBookmarked: filterMode == .bookmarked,
            mutedDomains: container.downloadSettings.mutedDomains
        )) ?? []
        stories = fetched
        await loadReadingMinutes(for: fetched)
    }

    private func loadReadingMinutes(for list: [Story]) async {
        let ids = list.map(\.id)
        readingMinutesByStoryID = (try? await container.repository.fetchEstimatedReadingMinutes(storyIDs: ids)) ?? [:]
    }

    private func refreshFromNetwork() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        _ = try? await container.syncCoordinator.refreshFeed(selectedFeed, limit: 50)
        await reloadLocal()
    }
}

private struct StoryRowView: View {
    let story: Story
    let readingMinutes: Int?
    let downloadProgress: Double?
    let onQuickDownload: () -> Void

    private var compactAge: String {
        let seconds = max(0, Int(Date.now.timeIntervalSince(story.createdAt)))
        if seconds < 3600 { return "\(max(1, seconds / 60))m" }
        if seconds < 86_400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86_400)d"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text((story.domain ?? "Hacker News").uppercased())
                        .font(.caption2.weight(.bold))
                        .tracking(0.6)
                        .foregroundStyle(story.domain == nil ? Color.orange : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    if story.isBookmarked {
                        Image(systemName: "bookmark.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    }

                    Text(compactAge)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                Text(story.title)
                    .font(.system(.headline, design: .serif, weight: .semibold))
                    .lineSpacing(2)
                    .lineLimit(3)
                    .foregroundStyle(story.isRead ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 12) {
                    HStack(spacing: 3) {
                        Image(systemName: "arrowtriangle.up.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(.orange.opacity(0.85))
                        Text("\(story.score)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                    HStack(spacing: 3) {
                        Image(systemName: "bubble.right")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text("\(story.commentCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                    if let readingMinutes {
                        Text("\(readingMinutes)m read")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    Spacer(minLength: 0)
                }
            }

            quickDownloadAccessory
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(story.title), \(story.domain ?? "Hacker News"), \(story.offlineStatus.badgeLabel)")
        .accessibilityCustomContent("Points", "\(story.score) points")
        .accessibilityCustomContent("Comments", "\(story.commentCount) comments")
        .accessibilityCustomContent("Author", story.author)
        .accessibilityCustomContent("Posted", story.createdAt.formatted(.relative(presentation: .named)))
    }

    @ViewBuilder
    private var quickDownloadAccessory: some View {
        if let progress = downloadProgress {
            CircularDownloadProgressIcon(progress: progress, tint: .orange, size: 22)
                .frame(width: 30, height: 30)
                .accessibilityLabel("Downloading \(Int(progress * 100)) percent")
        } else if story.offlineStatus == .readerCached
            || story.offlineStatus == .webArchiveCached
            || story.offlineStatus == .pdfCached {
            Image(systemName: story.offlineStatus == .pdfCached ? "doc.fill" : "checkmark.circle.fill")
                .font(.system(size: 17))
                .foregroundStyle(.green)
                .frame(width: 30, height: 30)
                .accessibilityLabel("Saved offline")
        } else if story.offlineStatus == .commentsOnlyPaywalled {
            Image(systemName: "bubble.left.fill")
                .font(.system(size: 16))
                .foregroundStyle(.orange.opacity(0.85))
                .frame(width: 30, height: 30)
                .accessibilityLabel("Comments cached offline")
        } else {
            Button(action: onQuickDownload) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 19))
                    .foregroundStyle(.orange)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Download article for offline reading")
        }
    }
}

struct CircularDownloadProgressIcon: View {
    let progress: Double
    var tint: Color = .orange
    var size: CGFloat = 22

    var body: some View {
        ZStack {
            Circle().stroke(tint.opacity(0.24), lineWidth: 2.2)
            Circle()
                .trim(from: 0, to: min(1, max(0.06, progress)))
                .stroke(tint, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeInOut(duration: 0.28), value: progress)
            Image(systemName: "arrow.down")
                .font(.system(size: size * 0.45, weight: .bold))
                .foregroundStyle(tint)
        }
        .frame(width: size, height: size)
    }
}
