import ArticleArchiver
import HNCore
import SwiftUI

struct StoryRowView: View {
    let story: Story
    let readingMinutes: Int?
    let stageBox: StoryStageBox
    var processingSymbolName: String = "sparkles"
    let onQuickDownload: () -> Void
    var onSelectStory: (() -> Void)?
    var onSelectComments: (() -> Void)?

    private var newCommentCount: Int {
        guard story.lastKnownCommentCount > 0, story.commentCount > story.lastKnownCommentCount else { return 0 }
        return story.commentCount - story.lastKnownCommentCount
    }

    private var compactAge: String {
        let seconds = max(0, Int(Date.now.timeIntervalSince(story.createdAt)))
        if seconds < 3600 { return "\(max(1, seconds / 60))m" }
        if seconds < 86_400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86_400)d"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            if let onSelectStory {
                storyContent
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onSelectStory)
            } else {
                storyContent
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            StorySyncBadgeView(
                stageBox: stageBox,
                offlineStatus: story.offlineStatus,
                hasExternalURL: story.url != nil,
                isUnsupportedSource: story.url.map {
                    SocialPostArchiver.parseTarget(from: $0) == nil && SocialPostArchiver.unsupportedPlatformName(for: $0) != nil
                } ?? false,
                processingSymbolName: processingSymbolName,
                onQuickDownload: onQuickDownload
            )
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("qa.feed.row.\(story.id)")
        .accessibilityLabel("\(story.title), \(story.domain ?? "Hacker News"), \(story.offlineStatus.badgeLabel)")
        .accessibilityCustomContent("Points", "\(story.score) points")
        .accessibilityCustomContent("Comments", "\(story.commentCount) comments")
        .accessibilityCustomContent("Author", story.author)
        .accessibilityCustomContent("Posted", "\(compactAge) ago")
    }

    private var storyContent: some View {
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
                if !story.isExternalLinkPost {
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

                    commentCountBadge
                } else {
                    Text("Saved Link")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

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
    }

    @ViewBuilder
    private var commentCountBadge: some View {
        let label = HStack(spacing: 3) {
            Image(systemName: "bubble.right")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text("\(story.commentCount)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            if newCommentCount > 0 {
                Text("+\(newCommentCount)")
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(.orange)
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)

        if let onSelectComments {
            Button(action: onSelectComments) {
                label
                    .padding(.vertical, 2)
                    .padding(.horizontal, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Open \(story.commentCount) comments")
            .accessibilityIdentifier("qa.feed.row.\(story.id).comments")
        } else {
            label
        }
    }

}

/// Isolated subview that observes ONLY a single story's `StoryStageBox` so animating progress rings
/// never re-renders the surrounding `StoryRowView`, `StoryFeedView`, or context menus.
private struct StorySyncBadgeView: View {
    let stageBox: StoryStageBox
    let offlineStatus: OfflineStatus
    let hasExternalURL: Bool
    let isUnsupportedSource: Bool
    let processingSymbolName: String
    let onQuickDownload: () -> Void

    private var hasReadableOfflineArticle: Bool {
        switch offlineStatus {
        case .readerCached, .webArchiveCached, .pdfCached: true
        case .commentsOnlyPaywalled: !hasExternalURL
        case .stagedPendingProcessing, .webArchiveOnly, .notDownloaded, .downloading, .failed: false
        }
    }

    private var isStagedAwaitingProcessing: Bool {
        offlineStatus == .stagedPendingProcessing
    }

    private var isWebOnlyPartial: Bool {
        offlineStatus == .webArchiveOnly
    }

    private var isExtractionFailed: Bool {
        offlineStatus == .failed || (offlineStatus == .commentsOnlyPaywalled && hasExternalURL && !isUnsupportedSource)
    }

    private var transitionKey: Int {
        switch stageBox.stage {
        case .downloading: return 1
        case .downloadedPendingProcessing: return 2
        case .processing: return 3
        case nil:
            if hasReadableOfflineArticle { return 4 }
            if offlineStatus == .commentsOnlyPaywalled && isUnsupportedSource { return 5 }
            if isStagedAwaitingProcessing { return 8 }
            if isWebOnlyPartial { return 7 }
            return isExtractionFailed ? 6 : 0
        }
    }

    var body: some View {
        ZStack {
            switch stageBox.stage {
            case let .downloading(progress):
                CircularDownloadProgressIcon(progress: progress, symbolName: "arrow.down", tint: .orange, size: 22)
                    .transition(.scale(scale: 0.55).combined(with: .opacity))
                    .accessibilityLabel("Downloading \(Int(progress * 100)) percent")
            case .downloadedPendingProcessing:
                BreathingProcessingIcon(symbolName: processingSymbolName, tint: .blue, size: 17)
                    .transition(.scale(scale: 0.55).combined(with: .opacity))
                    .accessibilityLabel("Downloaded, waiting to process offline")
            case let .processing(progress):
                CircularDownloadProgressIcon(progress: progress, symbolName: processingSymbolName, tint: .blue, size: 22)
                    .transition(.scale(scale: 0.55).combined(with: .opacity))
                    .accessibilityLabel("Processing offline \(Int(progress * 100)) percent")
            case nil:
                if hasReadableOfflineArticle {
                    Image(systemName: offlineStatus == .pdfCached ? "doc.fill" : "checkmark.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.green)
                        .transition(.scale(scale: 0.55).combined(with: .opacity))
                        .accessibilityLabel("Saved offline")
                } else if offlineStatus == .commentsOnlyPaywalled && isUnsupportedSource {
                    Image(systemName: "hand.raised.slash")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .transition(.scale(scale: 0.55).combined(with: .opacity))
                        .accessibilityLabel("Source not supported offline; comments saved")
                } else if isStagedAwaitingProcessing {
                    BreathingProcessingIcon(symbolName: processingSymbolName, tint: .blue, size: 17)
                        .transition(.scale(scale: 0.55).combined(with: .opacity))
                        .accessibilityLabel("Downloaded offline, waiting to format")
                } else if isWebOnlyPartial {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 19))
                        .foregroundStyle(.yellow)
                        .frame(width: 30, height: 30)
                        .transition(.scale(scale: 0.55).combined(with: .opacity))
                        .accessibilityLabel("Saved offline in Web view only; clean Reader extraction unavailable")
                } else if isExtractionFailed {
                    Button(action: onQuickDownload) {
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 19))
                            .foregroundStyle(.yellow)
                            .frame(width: 30, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .transition(.scale(scale: 0.55).combined(with: .opacity))
                    .accessibilityLabel("Offline extraction failed, tap to retry")
                } else {
                    Button(action: onQuickDownload) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 19))
                            .foregroundStyle(.orange)
                            .frame(width: 30, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .transition(.scale(scale: 0.55).combined(with: .opacity))
                    .accessibilityLabel("Download post for offline reading")
                }
            }
        }
        .frame(width: 30, height: 30)
        .animation(.spring(response: 0.30, dampingFraction: 0.78), value: transitionKey)
    }
}

private struct BreathingProcessingIcon: View {
    let symbolName: String
    let tint: Color
    var size: CGFloat = 17
    @State private var isFaded = false

    var body: some View {
        Image(systemName: symbolName)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(tint)
            .opacity(isFaded ? 0.30 : 0.95)
            .animation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true), value: isFaded)
            .onAppear { isFaded = true }
    }
}

struct CircularDownloadProgressIcon: View {
    let progress: Double
    var symbolName: String = "arrow.down"
    var tint: Color = .orange
    var size: CGFloat = 22

    var body: some View {
        ZStack {
            Circle().stroke(tint.opacity(0.24), lineWidth: 2.2)
            Circle()
                .trim(from: 0, to: min(1, max(0.02, progress)))
                .stroke(tint, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.05), value: progress)
            Image(systemName: symbolName)
                .font(.system(size: size * 0.45, weight: .bold))
                .foregroundStyle(tint)
        }
        .frame(width: size, height: size)
    }
}

/// Equal-width segmented capsule whose boundaries stay fixed regardless of feed title,
/// and where tapping the already-selected segment smoothly scrolls back to the top.
struct FeedFilterSegmentedControl: View {
    @Binding var selection: FeedFilter
    let namespace: Namespace.ID
    let reduceMotion: Bool
    let onRetapActive: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(FeedFilter.allCases) { mode in
                let isSelected = selection == mode
                Button {
                    if isSelected {
                        onRetapActive()
                    } else if reduceMotion {
                        selection = mode
                    } else {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            selection = mode
                        }
                    }
                } label: {
                    Text(mode.rawValue)
                        .font(.subheadline.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 4)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(Color(.tertiarySystemBackground))
                                    .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                                    .matchedGeometryEffect(id: "activeFilterPill", in: namespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                .accessibilityIdentifier("qa.feed.filter.\(mode.rawValue.lowercased())")
            }
        }
        .padding(3)
        .background(Color(.secondarySystemFill), in: Capsule())
        .frame(maxWidth: .infinity)
    }
}
