import HNCore
import SwiftUI

struct ArticleEditorialLoadingView: View {
    let story: Story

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
                    Text("Fetching clean article & images...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 8)
            }
            .padding(22)
        }
    }
}

struct ArticleOfflineFallbackView: View {
    let story: Story
    let isOfflineError: Bool
    let onRetry: () -> Void
    let onOpenSafari: (URL) -> Void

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
                VStack(spacing: 12) {
                    Image(systemName: isOfflineError ? "wifi.slash" : "arrow.down.circle")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text(isOfflineError ? "Article Unavailable Offline" : "Couldn't Extract Clean Reader View")
                        .font(.headline)
                    Text("You can retry fetching the article or open the original page directly in Safari.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("Retry Download", action: onRetry)
                            .buttonStyle(.borderedProminent)
                        if let articleURL = story.url {
                            Button("Open in Safari") { onOpenSafari(articleURL) }
                                .buttonStyle(.bordered)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 20)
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
                    ForEach(ReaderColorTheme.allCases) { themeChoice in
                        Text(themeChoice.label).tag(themeChoice)
                    }
                }
                Picker("Font", selection: $bindable.typography.font) {
                    ForEach(ReaderFontChoice.allCases) { fontChoice in
                        Text(fontChoice.label).tag(fontChoice)
                    }
                }
                Stepper(
                    "Size: \(Int(bindable.typography.baseFontSizePt)) pt",
                    value: $bindable.typography.baseFontSizePt,
                    in: 13...30,
                    step: 1
                )
                Stepper(
                    "Line Height: \(String(format: "%.2f", bindable.typography.lineHeightMultiplier))×",
                    value: $bindable.typography.lineHeightMultiplier,
                    in: 1.2...2.2,
                    step: 0.1
                )
                Stepper(
                    "Letter Spacing: \(String(format: "%.1f", bindable.typography.letterSpacingPt)) pt",
                    value: $bindable.typography.letterSpacingPt,
                    in: 0.0...2.0,
                    step: 0.2
                )
            }
            .navigationTitle("Reader Typography")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}
