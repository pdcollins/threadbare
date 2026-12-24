import ArticleArchiver
import SwiftUI

enum BundledAboutDocument: String, Identifiable {
    case privacyPolicy
    case sourceCode
    case thirdPartyNotices

    var id: String { rawValue }

    var navTitle: String {
        switch self {
        case .privacyPolicy: "Privacy Policy"
        case .sourceCode: "GitHub Repository"
        case .thirdPartyNotices: "Third-Party Licenses"
        }
    }

    var eyebrow: String {
        switch self {
        case .privacyPolicy: "PRIVACY POLICY"
        case .sourceCode: "GITHUB · PDCOLLINS/THREADBARE"
        case .thirdPartyNotices: "OPEN-SOURCE LICENSES"
        }
    }

    var fallbackTitle: String {
        switch self {
        case .privacyPolicy: "Privacy Policy"
        case .sourceCode: "pdcollins/threadbare"
        case .thirdPartyNotices: "Third-Party Open-Source Notices"
        }
    }

    var byline: String {
        switch self {
        case .privacyPolicy: "Threadbare Reader · Zero Data Collection"
        case .sourceCode: "GitHub · pdcollins · Swift · MPL-2.0"
        case .thirdPartyNotices: "Open-Source Attributions"
        }
    }

    var resourceName: String {
        switch self {
        case .privacyPolicy: "PRIVACY_POLICY"
        case .sourceCode: "README"
        case .thirdPartyNotices: "THIRD_PARTY_NOTICES"
        }
    }

    var browserURL: URL {
        switch self {
        case .privacyPolicy:
            URL(string: "https://github.com/pdcollins/threadbare/blob/main/docs/PRIVACY_POLICY.md")!
        case .sourceCode:
            URL(string: "https://github.com/pdcollins/threadbare")!
        case .thirdPartyNotices:
            URL(string: "https://github.com/pdcollins/threadbare/blob/main/THIRD_PARTY_NOTICES.md")!
        }
    }
}

/// Presents bundled repository Markdown documents (Privacy Policy, README, Third-Party Licenses)
/// inside Threadbare's themed first-class Reader view with a direct Open in Browser button.
struct BundledDocumentReaderSheet: View {
    let document: BundledAboutDocument

    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    private var themeBackgroundUIColor: UIColor {
        container.typography.theme.swiftUIBackgroundColor.map { UIColor($0) } ?? .systemBackground
    }

    private var documentBaseDirectory: URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ThreadbareAboutDocs", isDirectory: true)
            .appendingPathComponent(document.rawValue, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var body: some View {
        NavigationStack {
            Group {
                if let styledHTML = buildStyledHTML() {
                    OfflineHTMLWebView(
                        content: .readerHTML(
                            html: styledHTML,
                            baseDirectory: documentBaseDirectory,
                            bodyKey: "about-\(document.rawValue)"
                        ),
                        backgroundColor: themeBackgroundUIColor,
                        themeCSS: ReaderStylesheet.css(for: container.typography),
                        onLinkTapped: { openURL($0) }
                    )
                } else {
                    ContentUnavailableView {
                        Label("Document Unavailable", systemImage: "doc.text")
                    } description: {
                        Text("You can view this document directly on GitHub.")
                    } actions: {
                        Button("Open in Browser") { openURL(document.browserURL) }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .background(container.typography.theme.swiftUIBackgroundColor ?? Color(.systemBackground))
            .navigationTitle(document.navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        openURL(document.browserURL)
                    } label: {
                        Label("Open in Browser", systemImage: "safari")
                    }
                }
            }
        }
    }

    private func buildStyledHTML() -> String? {
        guard let url = Bundle.main.url(forResource: document.resourceName, withExtension: "md"),
              let markdown = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        let parsed = BundledMarkdownRenderer.render(markdown, fallbackTitle: document.fallbackTitle)
        return container.typography.wrapReaderHTML(
            metadata: ReaderArticleMetadata(
                title: parsed.title,
                domain: document.eyebrow,
                byline: document.byline,
                excerpt: parsed.excerpt
            ),
            bodyHTML: parsed.bodyHTML
        )
    }
}

private enum BundledMarkdownRenderer {
    private static let repoBlobBase = "https://github.com/pdcollins/threadbare/blob/main/"

    struct RenderedDocument {
        let title: String
        let excerpt: String?
        let bodyHTML: String
    }

    private struct ParserState {
        var title: String
        var excerpt: String?
        var consumedTitle = false
        var html: [String] = []
        var inCodeBlock = false
        var codeLines: [String] = []
        var inUnorderedList = false
        var inOrderedList = false
        var tableLines: [String] = []
        var insideCenteredHTMLBlock = false
        var centeredBuffer: [String] = []

        mutating func closeLists() {
            if inUnorderedList { html.append("</ul>"); inUnorderedList = false }
            if inOrderedList { html.append("</ol>"); inOrderedList = false }
        }

        mutating func flushTable() {
            guard !tableLines.isEmpty else { return }
            html.append(BundledMarkdownRenderer.renderTable(tableLines))
            tableLines.removeAll()
        }
    }

    static func render(_ markdown: String, fallbackTitle: String) -> RenderedDocument {
        var state = ParserState(title: fallbackTitle)
        for rawLine in markdown.components(separatedBy: .newlines) {
            processLine(rawLine, state: &state)
        }
        state.flushTable()
        state.closeLists()
        if state.inCodeBlock && !state.codeLines.isEmpty {
            state.html.append("<pre><code>\(escapeHTML(state.codeLines.joined(separator: "\n")))</code></pre>")
        }
        return RenderedDocument(title: state.title, excerpt: state.excerpt, bodyHTML: state.html.joined(separator: "\n"))
    }

    private static func processLine(_ rawLine: String, state: inout ParserState) {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") {
            state.flushTable()
            state.closeLists()
            if state.inCodeBlock {
                state.html.append("<pre><code>\(escapeHTML(state.codeLines.joined(separator: "\n")))</code></pre>")
                state.codeLines.removeAll()
            }
            state.inCodeBlock.toggle()
            return
        }
        if state.inCodeBlock {
            state.codeLines.append(rawLine)
            return
        }
        if consumeGitHubHeaderHTML(trimmed, state: &state) { return }
        if trimmed.hasPrefix("|") && trimmed.hasSuffix("|") {
            state.closeLists()
            state.tableLines.append(trimmed)
            return
        }
        state.flushTable()
        if trimmed.isEmpty {
            state.closeLists()
            return
        }
        appendMarkdownBlock(trimmed, state: &state)
    }

    private static func consumeGitHubHeaderHTML(_ trimmed: String, state: inout ParserState) -> Bool {
        let lower = trimmed.lowercased()
        if state.insideCenteredHTMLBlock {
            state.centeredBuffer.append(trimmed)
            if lower.contains("</p>") || lower.contains("</div>") {
                state.insideCenteredHTMLBlock = false
                let joined = state.centeredBuffer.joined(separator: " ")
                state.centeredBuffer.removeAll()
                extractExcerptIfPlain(joined, into: &state.excerpt)
            }
            return true
        }
        if lower.hasPrefix("<p align=") || lower.hasPrefix("<div align=") {
            if lower.contains("</p>") || lower.contains("</div>") {
                extractExcerptIfPlain(trimmed, into: &state.excerpt)
            } else {
                state.insideCenteredHTMLBlock = true
                state.centeredBuffer = [trimmed]
            }
            return true
        }
        if lower.hasPrefix("<h1") {
            let headingText = stripHTMLTags(trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
            if !headingText.isEmpty && !state.consumedTitle {
                state.title = headingText
                state.consumedTitle = true
            }
            return true
        }
        return lower.hasPrefix("<img ") || (lower.hasPrefix("<a ") && lower.contains("<img "))
    }

    private static func extractExcerptIfPlain(_ rawHTML: String, into excerpt: inout String?) {
        guard !rawHTML.lowercased().contains("<img"), excerpt == nil else { return }
        let plain = stripHTMLTags(rawHTML).trimmingCharacters(in: .whitespacesAndNewlines)
        if !plain.isEmpty { excerpt = plain }
    }

    private static func appendMarkdownBlock(_ trimmed: String, state: inout ParserState) {
        if !state.consumedTitle, trimmed.hasPrefix("# ") {
            state.title = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            state.consumedTitle = true
            return
        }
        if let heading = renderHeading(trimmed) {
            state.closeLists()
            state.html.append(heading)
            return
        }
        if trimmed == "---" || trimmed == "***" {
            state.closeLists()
            state.html.append("<hr />")
        } else if trimmed.hasPrefix("> ") {
            state.closeLists()
            state.html.append("<blockquote><p>\(inline(String(trimmed.dropFirst(2))))</p></blockquote>")
        } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
            if state.inOrderedList { state.html.append("</ol>"); state.inOrderedList = false }
            if !state.inUnorderedList { state.html.append("<ul>"); state.inUnorderedList = true }
            state.html.append("<li>\(inline(String(trimmed.dropFirst(2))))</li>")
        } else if let dotRange = trimmed.range(of: #"^\d+\.\s+"#, options: .regularExpression) {
            if state.inUnorderedList { state.html.append("</ul>"); state.inUnorderedList = false }
            if !state.inOrderedList { state.html.append("<ol>"); state.inOrderedList = true }
            state.html.append("<li>\(inline(String(trimmed[dotRange.upperBound...])))</li>")
        } else {
            state.closeLists()
            state.html.append("<p>\(inline(trimmed))</p>")
        }
    }

    private static func renderHeading(_ trimmed: String) -> String? {
        if trimmed.hasPrefix("#### ") { return "<h4>\(inline(String(trimmed.dropFirst(5))))</h4>" }
        if trimmed.hasPrefix("### ") { return "<h3>\(inline(String(trimmed.dropFirst(4))))</h3>" }
        if trimmed.hasPrefix("## ") { return "<h2>\(inline(String(trimmed.dropFirst(3))))</h2>" }
        if trimmed.hasPrefix("# ") { return "<h2>\(inline(String(trimmed.dropFirst(2))))</h2>" }
        return nil
    }

    private static func stripHTMLTags(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
    }

    private static func renderTable(_ rows: [String]) -> String {
        let parsed = rows.map { row in
            row.trimmingCharacters(in: CharacterSet(charactersIn: "|"))
                .components(separatedBy: "|")
                .map { $0.trimmingCharacters(in: .whitespaces) }
        }
        guard !parsed.isEmpty else { return "" }
        let header = parsed[0]
        let bodyRows = parsed.dropFirst().filter { cells in
            !cells.allSatisfy { $0.allSatisfy { $0 == "-" || $0 == ":" || $0 == " " } }
        }
        var out = "<div class=\"tb-table-wrap\"><table><thead><tr>"
        for cell in header { out += "<th>\(inline(cell))</th>" }
        out += "</tr></thead><tbody>"
        for row in bodyRows {
            out += "<tr>"
            for cell in row { out += "<td>\(inline(cell))</td>" }
            out += "</tr>"
        }
        out += "</tbody></table></div>"
        return out
    }

    private static func inline(_ text: String) -> String {
        var result = escapeHTML(text)
        result = result.replacingOccurrences(of: #"!\[[^\]]*\]\([^)\s]+\)"#, with: "", options: .regularExpression)
        if let regex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\(([^)\s]+)\)"#) {
            let nsText = result as NSString
            let matches = regex.matches(in: result, range: NSRange(location: 0, length: nsText.length))
            for match in matches.reversed() {
                let label = nsText.substring(with: match.range(at: 1))
                let rawHref = nsText.substring(with: match.range(at: 2))
                let resolvedHref: String
                if rawHref.hasPrefix("http://") || rawHref.hasPrefix("https://") || rawHref.hasPrefix("mailto:") {
                    resolvedHref = rawHref
                } else {
                    let cleanPath = rawHref.hasPrefix("/") ? String(rawHref.dropFirst()) : rawHref
                    resolvedHref = repoBlobBase + cleanPath
                }
                let anchor = "<a href=\"\(resolvedHref)\">\(label)</a>"
                result = (result as NSString).replacingCharacters(in: match.range, with: anchor)
            }
        }
        result = result.replacingOccurrences(of: #"`([^`]+)`"#, with: "<code>$1</code>", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\*\*([^*]+)\*\*"#, with: "<strong>$1</strong>", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\*([^*]+)\*"#, with: "<em>$1</em>", options: .regularExpression)
        return result
    }

    private static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
