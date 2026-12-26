import HNCore
import SwiftUI

struct HighlightDraft: Identifiable, Equatable {
    let id = UUID()
    let quote: String
    let note: String

    init(quote: String = "", note: String = "") {
        self.quote = quote
        self.note = note
    }
}

struct HighlightComposerSheet: View {
    let story: Story
    let initialQuote: String
    let initialNote: String
    let onSaved: () async -> Void

    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss
    @State private var quote: String
    @State private var note: String

    init(story: Story, initialQuote: String = "", initialNote: String = "", onSaved: @escaping () async -> Void) {
        self.story = story
        self.initialQuote = initialQuote
        self.initialNote = initialNote
        self.onSaved = onSaved
        self._quote = State(initialValue: initialQuote)
        self._note = State(initialValue: initialNote)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Quoted Passage") {
                    TextEditor(text: $quote).frame(minHeight: 90)
                        .accessibilityIdentifier("qa.highlight.quote")
                }
                Section("Personal Note (Optional)") {
                    TextField("Add note...", text: $note)
                        .accessibilityIdentifier("qa.highlight.note")
                }
            }
            .navigationTitle("Save Highlight")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("qa.highlight.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            let cleanQuote = quote.trimmingCharacters(in: .whitespacesAndNewlines)
                            let cleanNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
                            let highlight = ReadingHighlight(
                                storyID: story.id,
                                quotedText: cleanQuote,
                                note: cleanNote.isEmpty ? nil : cleanNote
                            )
                            try? await container.repository.ensureStoryExists(story)
                            try? await container.repository.saveHighlight(highlight)
                            container.notifyLibraryChanged()
                            container.scheduleAutoCloudSync()
                            await onSaved()
                            dismiss()
                        }
                    }
                    .disabled(quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("qa.highlight.save")
                }
            }
        }
    }
}

struct FindInPageBar: View {
    @Bindable var controller: ReaderFindController
    let onDone: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                TextField("Find in page", text: Binding(
                    get: { controller.query },
                    set: { controller.search($0) }
                ))
                .textFieldStyle(.plain)
                .font(.subheadline)
                .focused($isFocused)
                .submitLabel(.search)
                .onSubmit { controller.nextMatch() }
                .accessibilityIdentifier("qa.find.field")
                if !controller.query.isEmpty {
                    Text(controller.totalMatches > 0 ? "\(controller.currentMatchIndex)/\(controller.totalMatches)" : "0")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 10))

            Button { controller.previousMatch() } label: {
                Image(systemName: "chevron.up").frame(width: 28, height: 28)
            }
            .disabled(controller.totalMatches == 0)
            .accessibilityLabel("Previous match")

            Button { controller.nextMatch() } label: {
                Image(systemName: "chevron.down").frame(width: 28, height: 28)
            }
            .disabled(controller.totalMatches == 0)
            .accessibilityLabel("Next match")

            Button("Done") {
                controller.clear()
                onDone()
            }
            .font(.subheadline.weight(.semibold))
            .accessibilityIdentifier("qa.find.done")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(.systemBackground))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("qa.find.bar")
        .onAppear { isFocused = true }
    }
}

struct ReaderThemeSheet: View {
    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss

    private var previewBodyFont: Font {
        let size = container.typography.baseFontSizePt
        if let customName = container.typography.font.previewPostScriptFontName {
            return .custom(customName, size: size)
        }
        switch container.typography.font {
        case .newYorkSerif: return .system(size: size, design: .serif)
        case .sfMono: return .system(size: size, design: .monospaced)
        default: return .system(size: size, design: .default)
        }
    }

    private var previewTitleFont: Font {
        let size = min(22, container.typography.baseFontSizePt + 2)
        if let customName = container.typography.font.previewPostScriptFontName {
            return .custom(customName, size: size).weight(.bold)
        }
        return .system(size: size, weight: .bold, design: .serif)
    }

    private var previewTextColor: Color {
        switch container.typography.theme {
        case .system: .primary
        case .light: Color(red: 0.10, green: 0.10, blue: 0.11)
        case .sepia: Color(red: 0.21, green: 0.16, blue: 0.12)
        case .dark, .trueBlackOLED: Color(red: 0.93, green: 0.93, blue: 0.94)
        }
    }

    var body: some View {
        @Bindable var bindable = container
        NavigationStack {
            Form {
                Section("Live Preview") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Offline Reading Typography")
                            .font(previewTitleFont)
                            .foregroundStyle(previewTextColor)
                        Text("Clean, distraction-free prose tuned for flights and late-night commutes.")
                            .font(previewBodyFont)
                            .tracking(container.typography.letterSpacingPt)
                            .lineSpacing(max(0, (container.typography.lineHeightMultiplier - 1.0) * 8))
                            .foregroundStyle(previewTextColor)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(container.typography.theme.swiftUIBackgroundColor ?? Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                }
                Section("Appearance") {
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
            }
            .navigationTitle("Reader Typography")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.accessibilityIdentifier("qa.theme.done") } }
        }
        .presentationDetents([.medium, .large])
    }
}
