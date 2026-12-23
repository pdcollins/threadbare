import HNCore
import SwiftUI
import UIKit

struct ShareSheetPayload: Identifiable {
    let id = UUID()
    let items: [Any]
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct ArticleShareMenu: View {
    let story: Story
    let onShareArticleLink: (URL) -> Void
    let onShareHNLink: () -> Void
    let onExportAsBook: () -> Void
    let onExportMarkdown: () -> Void

    var body: some View {
        Menu {
            if let articleURL = story.url {
                Button { onShareArticleLink(articleURL) } label: { Label("Share Article Link", systemImage: "link") }
            }
            Button(action: onShareHNLink) { Label("Share Hacker News Link", systemImage: "bubble.left.and.bubble.right") }
            Divider()
            Button(action: onExportAsBook) { Label("Export as Book", systemImage: "book") }
            Button(action: onExportMarkdown) { Label("Export as Markdown", systemImage: "doc.plaintext") }
        } label: {
            Label("Share", systemImage: "square.and.arrow.up")
        }
    }
}

struct ArticlePaywallBanner: View {
    let articleURL: URL?
    let onOpenInBrowser: (URL) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.doc").foregroundStyle(.orange)
            Text("Site blocked offline extraction. Comments are saved offline.")
                .font(.caption).lineLimit(2)
            Spacer()
            if let articleURL {
                Button("Browser") { onOpenInBrowser(articleURL) }
                    .font(.caption.bold()).buttonStyle(.bordered).controlSize(.mini)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.orange.opacity(0.14))
    }
}

struct EmbeddedLinksStripView: View {
    let links: [URL]
    let cachedArchives: [URL: ArchivedArticle]
    let onSelect: (URL) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(links, id: \.absoluteString) { link in
                    let cached = cachedArchives[link]
                    let host = link.host?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression) ?? "Link"
                    Button {
                        onSelect(link)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Text(host.uppercased())
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.orange)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if cached != nil {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.green)
                                } else {
                                    Image(systemName: "arrow.up.right")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(cached?.extractedTitle ?? link.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).replacingOccurrences(of: "-", with: " "))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            if let minutes = cached?.estimatedReadingMinutes {
                                Text("\(minutes)m read · Offline")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(10)
                        .frame(width: 210, alignment: .leading)
                        .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(Color(.systemBackground))
    }
}

struct ArticleEditorialLoadingView: View {
    let story: Story
    var statusText: String = "Downloading..."

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let domain = story.domain {
                    Text(domain.uppercased())
                        .font(.caption2.bold())
                        .tracking(1.1)
                        .foregroundStyle(.orange)
                }
                Text(story.title)
                    .font(.system(.title, design: .serif, weight: .bold))
                Text("by \(story.author) · ▲ \(story.score)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Divider()
                HStack(spacing: 10) {
                    ProgressView()
                    Text(statusText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 8)
            }
            .padding(22)
        }
    }
}

struct ArticleDiscussionOnlyPostView: View {
    let story: Story
    var onOpenComments: (() -> Void)?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("HACKER NEWS")
                    .font(.caption2.bold())
                    .tracking(1.1)
                    .foregroundStyle(.orange)
                Text(story.title)
                    .font(.system(.title, design: .serif, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Text("by \(story.author) · ▲ \(story.score) · \(story.commentCount) \(story.commentCount == 1 ? "comment" : "comments")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    Text("This is a Hacker News discussion post with no external article link.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let onOpenComments {
                        Button(action: onOpenComments) {
                            Label(
                                story.commentCount > 0 ? "Read \(story.commentCount) Comments" : "Open Comments",
                                systemImage: "bubble.left.and.bubble.right"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                    }
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(22)
        }
    }
}

struct ArticleUnsupportedSourceView: View {
    let story: Story
    let platformName: String
    let onOpenInBrowser: (URL) -> Void
    var onOpenComments: (() -> Void)?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let domain = story.domain {
                    Text(domain.uppercased())
                        .font(.caption2.bold())
                        .tracking(1.1)
                        .foregroundStyle(.orange)
                }
                Text(story.title)
                    .font(.system(.title2, design: .serif, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Text("by \(story.author) · ▲ \(story.score)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Divider()

                if let articleURL = story.url {
                    Button {
                        onOpenInBrowser(articleURL)
                    } label: {
                        unsupportedCardBody(hasLink: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens \(platformName) in your default browser")
                } else {
                    unsupportedCardBody(hasLink: false)
                }

                if let onOpenComments {
                    Button(action: onOpenComments) {
                        Label(
                            story.commentCount > 0 ? "Read \(story.commentCount) Comments" : "Read Comments",
                            systemImage: "bubble.left.and.bubble.right"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }
            .padding(22)
        }
    }

    private func unsupportedCardBody(hasLink: Bool) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "hand.raised.slash")
                .font(.largeTitle)
                .foregroundStyle(.orange)
            Text("\(platformName) Isn't Supported Offline")
                .font(.headline)
                .foregroundStyle(.primary)
            Text("\(platformName) requires sign-in or restricts automated offline extraction. Tap to view the original post in your browser.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if hasLink {
                Label("View in Browser", systemImage: "arrow.up.right.square")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Color.orange, in: Capsule())
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(22)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
        )
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

struct ArticleOfflineFallbackView: View {
    let story: Story
    let isOfflineError: Bool
    var pdfSizeLimitMB: Int?
    let onRetry: () -> Void
    var onOpenSettings: (() -> Void)?
    let onOpenInBrowser: (URL) -> Void

    private var iconName: String { pdfSizeLimitMB != nil ? "doc.badge.ellipsis" : (isOfflineError ? "wifi.slash" : "arrow.down.circle") }
    private var headlineText: String { pdfSizeLimitMB != nil ? "PDF Exceeds Size Limit" : (isOfflineError ? "Article Unavailable Offline" : "Couldn't Extract Clean Reader View") }
    private var detailText: String {
        if let limit = pdfSizeLimitMB {
            return "This PDF is larger than your current \(limit) MB Max PDF Size setting. Raise the limit in Settings and tap Retry Download."
        }
        return "You can retry fetching the article or open the original page in your browser."
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let domain = story.domain {
                    Text(domain.uppercased()).font(.caption2.bold()).tracking(1.1).foregroundStyle(.orange)
                }
                Text(story.title).font(.system(.title2, design: .serif, weight: .bold)).accessibilityAddTraits(.isHeader)
                Text("by \(story.author) · ▲ \(story.score)").font(.caption).foregroundStyle(.secondary)
                Divider()
                VStack(spacing: 12) {
                    Image(systemName: iconName).font(.largeTitle).foregroundStyle(pdfSizeLimitMB != nil ? Color.orange : Color.secondary)
                    Text(headlineText).font(.headline)
                    Text(detailText).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    HStack(spacing: 10) {
                        if pdfSizeLimitMB != nil, let onOpenSettings {
                            Button("Settings", action: onOpenSettings).buttonStyle(.borderedProminent).tint(.orange)
                        }
                        Button("Retry Download", action: onRetry).buttonStyle(.borderedProminent)
                        if let articleURL = story.url {
                            Button("Open in Browser") { onOpenInBrowser(articleURL) }.buttonStyle(.bordered)
                        }
                    }
                }
                .frame(maxWidth: .infinity).padding(.top, 20)
            }
            .padding(22)
        }
    }
}

struct HighlightComposerSheet: View {
    let storyID: Int
    let onSaved: () async -> Void

    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss
    @State private var quote = ""
    @State private var note = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Quoted Passage") {
                    TextEditor(text: $quote).frame(minHeight: 80)
                }
                Section("Personal Note (Optional)") {
                    TextField("Add note...", text: $note)
                }
            }
            .navigationTitle("Save Highlight")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            let highlight = ReadingHighlight(
                                storyID: storyID,
                                quotedText: quote,
                                note: note.isEmpty ? nil : note
                            )
                            try? await container.repository.saveHighlight(highlight)
                            await onSaved()
                            dismiss()
                        }
                    }
                    .disabled(quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

struct ReaderThemeSheet: View {
    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var bindable = container
        NavigationStack {
            Form {
                Picker("Theme", selection: $bindable.typography.theme) {
                    ForEach(ReaderColorTheme.allCases) { Text($0.label).tag($0) }
                }
                Picker("Font", selection: $bindable.typography.font) {
                    ForEach(ReaderFontChoice.allCases) { Text($0.label).tag($0) }
                }
                Stepper("Size: \(Int(bindable.typography.baseFontSizePt)) pt", value: $bindable.typography.baseFontSizePt, in: 13...30, step: 1)
                Stepper("Line Height: \(String(format: "%.2f", bindable.typography.lineHeightMultiplier))×", value: $bindable.typography.lineHeightMultiplier, in: 1.2...2.2, step: 0.1)
                Stepper("Letter Spacing: \(String(format: "%.1f", bindable.typography.letterSpacingPt)) pt", value: $bindable.typography.letterSpacingPt, in: 0.0...2.0, step: 0.2)
            }
            .navigationTitle("Reader Typography")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium])
    }
}
