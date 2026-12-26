import ArticleArchiver
import HNCore
import SwiftUI
import UIKit

struct OfflineStatusBannerView: View {
    let isShowingOfflineFilter: Bool
    let didAttemptOfflineRefresh: Bool
    let onSwitchToOffline: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi.slash")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
            Text(didAttemptOfflineRefresh
                 ? "You're offline. Showing saved posts."
                 : "Offline Mode")
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if !isShowingOfflineFilter {
                Button("Show Offline", action: onSwitchToOffline)
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .tint(.orange)
                    .controlSize(.mini)
                    .accessibilityIdentifier("qa.banner.offline.showOffline")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("qa.banner.offline")
    }
}

struct FlightPackProgressBannerView: View {
    let progress: SyncProgress
    let processingSymbolName: String
    let onCancel: () -> Void

    private var progressFraction: Double {
        guard progress.total > 0 else { return 0 }
        return min(1, max(0, Double(progress.completed) / Double(progress.total)))
    }

    private var isProcessing: Bool {
        progress.phase == .processing || progress.phase == .downloadedAwaitingForeground
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: isProcessing ? processingSymbolName : "arrow.down.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isProcessing ? .blue : .orange)
                Text("\(progress.phase.label) \(progress.completed)/\(max(1, progress.total))")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                Text("· \(progress.currentTitle)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel download")
                .accessibilityIdentifier("qa.banner.flightPack.cancel")
            }
            ProgressView(value: progressFraction)
                .tint(isProcessing ? .blue : .orange)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("qa.banner.flightPack")
    }
}

struct StoryFeedEmptyStateView: View {
    let filterMode: FeedFilter
    let searchText: String
    let isOnline: Bool
    let hideReadStories: Bool
    let onDownloadPack: () -> Void
    let onShowReadStories: () -> Void
    let onClearSearch: () -> Void

    private var trimmedSearch: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        if !trimmedSearch.isEmpty {
            ContentUnavailableView {
                Label("No Results", systemImage: "magnifyingglass")
            } description: {
                Text(searchEmptyMessage)
            } actions: {
                Button("Clear Search", action: onClearSearch)
                    .buttonStyle(.bordered)
            }
        } else if filterMode == .offlineOnly {
            ContentUnavailableView {
                Label("No Offline Posts Yet", systemImage: "airplane.circle")
            } description: {
                Text("Download a Flight Pack or tap the download button on any post to read without signal.")
            } actions: {
                if isOnline {
                    Button("Download Top Posts", action: onDownloadPack)
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                }
            }
        } else if filterMode == .bookmarked {
            ContentUnavailableView(
                "No Bookmarked Posts",
                systemImage: "bookmark",
                description: Text("Swipe right on any post or tap Bookmark while reading to save it here.")
            )
        } else if hideReadStories {
            ContentUnavailableView {
                Label("All Caught Up", systemImage: "checkmark.circle")
            } description: {
                Text("Every post in this feed has been marked read.")
            } actions: {
                Button("Show Read Posts", action: onShowReadStories)
                    .buttonStyle(.bordered)
            }
        } else {
            ContentUnavailableView(
                isOnline ? "Loading Posts..." : "You're Offline",
                systemImage: isOnline ? "newspaper" : "wifi.slash",
                description: Text(isOnline
                                  ? "Pull down to refresh the feed."
                                  : "Connect to the internet to fetch fresh Hacker News posts.")
            )
        }
    }

    private var searchEmptyMessage: String {
        switch filterMode {
        case .offlineOnly: "No saved offline posts match \"\(trimmedSearch)\"."
        case .bookmarked: "No bookmarked posts match \"\(trimmedSearch)\"."
        case .all: "No posts match \"\(trimmedSearch)\" within your search timeframe."
        }
    }
}

struct StoryRowContextMenuContent: View {
    let story: Story
    let onRedownload: () -> Void
    let onToggleBookmark: () -> Void
    let onListenNow: () -> Void
    let onQueueAudio: () -> Void
    let onShareURL: (URL) -> Void
    let onOpenURL: (URL) -> Void
    let onMuteDomain: (String) -> Void

    var body: some View {
        let shareURL = story.url ?? story.hackerNewsWebURL
        Button(action: onRedownload) {
            Label(story.offlineStatus.isAvailableOffline ? "Re-download Offline" : "Download for Offline", systemImage: "arrow.down.circle")
        }
        Button(action: onToggleBookmark) {
            Label(story.isBookmarked ? "Remove Bookmark" : "Bookmark", systemImage: story.isBookmarked ? "bookmark.slash" : "bookmark")
        }
        Menu {
            Button(action: onListenNow) { Label("Listen Now", systemImage: "play.circle") }
            Button(action: onQueueAudio) { Label("Add to Queue", systemImage: "text.badge.plus") }
        } label: {
            Label("Listen", systemImage: "headphones")
        }
        Divider()
        Button { onShareURL(shareURL) } label: { Label("Share Link", systemImage: "square.and.arrow.up") }
        Button { UIPasteboard.general.url = shareURL } label: { Label("Copy Link", systemImage: "doc.on.doc") }
        if let articleURL = story.url {
            Button { onOpenURL(articleURL) } label: { Label("Open Link in Browser", systemImage: "safari") }
        }
        if !story.isExternalLinkPost {
            Button { onOpenURL(story.hackerNewsWebURL) } label: { Label("Open Hacker News in Browser", systemImage: "arrow.up.right.square") }
        }
        if let domain = story.domain, !domain.isEmpty {
            Divider()
            Button(role: .destructive) { onMuteDomain(domain) } label: { Label("Mute \(domain)", systemImage: "eye.slash") }
        }
    }
}

struct FeedTitleMenuButton: View {
    @Binding var selectedFeed: FeedType
    let showChevron: Bool

    var body: some View {
        Menu {
            Picker("Feed", selection: $selectedFeed) {
                ForEach(FeedType.allCases) { Text($0.displayName).tag($0) }
            }
        } label: {
            if showChevron {
                HStack(spacing: 5) {
                    Text(selectedFeed.displayName).font(.system(.title2, weight: .bold)).foregroundStyle(.primary)
                    Image(systemName: "chevron.down").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                }
            } else {
                Text(selectedFeed.displayName)
                    .font(.system(.title3, weight: .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(width: 56, alignment: .leading)
            }
        }
        .accessibilityLabel("Current feed: \(selectedFeed.displayName)")
        .accessibilityIdentifier("qa.feed.titleMenu")
    }
}

struct StoryFeedHeaderBar: View {
    @Binding var selectedFeed: FeedType
    @Binding var filterMode: FeedFilter
    let isStandardCompactPhone: Bool
    let isSplitSidebar: Bool
    let namespace: Namespace.ID
    let reduceMotion: Bool
    let onRetapActive: () -> Void

    var body: some View {
        if isStandardCompactPhone {
            FeedFilterSegmentedControl(selection: $filterMode, namespace: namespace, reduceMotion: reduceMotion, onRetapActive: onRetapActive)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        } else if isSplitSidebar {
            VStack(alignment: .leading, spacing: 8) {
                FeedTitleMenuButton(selectedFeed: $selectedFeed, showChevron: true)
                FeedFilterSegmentedControl(selection: $filterMode, namespace: namespace, reduceMotion: reduceMotion, onRetapActive: onRetapActive)
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 8)
        } else {
            HStack(spacing: 10) {
                FeedTitleMenuButton(selectedFeed: $selectedFeed, showChevron: false)
                Rectangle().fill(Color.primary.opacity(0.18)).frame(width: 1, height: 20)
                FeedFilterSegmentedControl(selection: $filterMode, namespace: namespace, reduceMotion: reduceMotion, onRetapActive: onRetapActive)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }
}
