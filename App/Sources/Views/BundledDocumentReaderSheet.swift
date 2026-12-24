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

    static func render(_ markdown: String, fallbackTitle: String) -> RenderedDocument {
        let lines = markdown.components(separatedBy: .newlines)
        var title = fallbackTitle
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

        func closeLists() {
            if inUnorderedList { html.append("</ul>"); inUnorderedList = false }
            if inOrderedList { html.append("</ol>"); inOrderedList = false }
        }

        func flushTable() {
            guard !tableLines.isEmpty else { return }
            html.append(renderTable(tableLines))
            tableLines.removeAll()
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                flushTable()
                closeLists()
                if inCodeBlock {
                    html.append("<pre><code>\(escapeHTML(codeLines.joined(separator: "\n")))</code></pre>")
                    codeLines.removeAll()
                }
                inCodeBlock.toggle()
                continue
            }
            if inCodeBlock {
                codeLines.append(rawLine)
                continue
            }

            // Handle GitHub README centered HTML header/badge blocks cleanly without leaking raw tags
            if insideCenteredHTMLBlock {
                centeredBuffer.append(trimmed)
                if trimmed.lowercased().contains("</p>") || trimmed.lowercased().contains("</div>") {
                    insideCenteredHTMLBlock = false
                    let joined = centeredBuffer.joined(separator: " ")
                    centeredBuffer.removeAll()
                    if !joined.lowercased().contains("<img") {
                        let plain = stripHTMLTags(joined).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !plain.isEmpty && excerpt == nil {
                            excerpt = plain
                        }
                    }
                }
                continue
            }
            if trimmed.lowercased().hasPrefix("<p align=") || trimmed.lowercased().hasPrefix("<div align=") {
                if trimmed.lowercased().contains("</p>") || trimmed.lowercased().contains("</div>") {
                    if !trimmed.lowercased().contains("<img") {
                        let plain = stripHTMLTags(trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !plain.isEmpty && excerpt == nil { excerpt = plain }
                    }
                } else {
                    insideCenteredHTMLBlock = true
                    centeredBuffer = [trimmed]
                }
                continue
            }
            if trimmed.lowercased().hasPrefix("<h1") {
                let headingText = stripHTMLTags(trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
                if !headingText.isEmpty && !consumedTitle {
                    title = headingText
                    consumedTitle = true
                }
                continue
            }
            if trimmed.lowercased().hasPrefix("<img ") || trimmed.lowercased().hasPrefix("<a ") && trimmed.lowercased().contains("<img ") {
                continue
            }

            if trimmed.hasPrefix("|") && trimmed.hasSuffix("|") {
                closeLists()
                tableLines.append(trimmed)
                continue
            } else {
                flushTable()
            }

            if trimmed.isEmpty {
                closeLists()
                continue
            }

            if !consumedTitle, trimmed.hasPrefix("# ") {
                title = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                consumedTitle = true
                continue
            }
            if trimmed.hasPrefix("#### ") {
                closeLists()
                html.append("<h4>\(inline(String(trimmed.dropFirst(5))))</h4>")
            } else if trimmed.hasPrefix("### ") {
                closeLists()
                html.append("<h3>\(inline(String(trimmed.dropFirst(4))))</h3>")
            } else if trimmed.hasPrefix("## ") {
                closeLists()
                html.append("<h2>\(inline(String(trimmed.dropFirst(3))))</h2>")
            } else if trimmed.hasPrefix("# ") {
                closeLists()
                html.append("<h2>\(inline(String(trimmed.dropFirst(2))))</h2>")
            } else if trimmed == "---" || trimmed == "***" {
                closeLists()
                html.append("<hr />")
            } else if trimmed.hasPrefix("> ") {
                closeLists()
                html.append("<blockquote><p>\(inline(String(trimmed.dropFirst(2))))</p></blockquote>")
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                if inOrderedList { html.append("</ol>"); inOrderedList = false }
                if !inUnorderedList { html.append("<ul>"); inUnorderedList = true }
                html.append("<li>\(inline(String(trimmed.dropFirst(2))))</li>")
            } else if let dotRange = trimmed.range(of: #"^\d+\.\s+"#, options: .regularExpression) {
                if inUnorderedList { html.append("</ul>"); inUnorderedList = false }
                if !inOrderedList { html.append("<ol>"); inOrderedList = true }
                html.append("<li>\(inline(String(trimmed[dotRange.upperBound...])))</li>")
            } else {
                closeLists()
                html.append("<p>\(inline(trimmed))</p>")
            }
        }
        flushTable()
        closeLists()
        if inCodeBlock && !codeLines.isEmpty {
            html.append("<pre><code>\(escapeHTML(codeLines.joined(separator: "\n")))</code></pre>")
        }
        return RenderedDocument(title: title, excerpt: excerpt, bodyHTML: html.joined(separator: "\n"))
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
            let ns = result as NSString
            let matches = regex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let label = ns.substring(with: match.range(at: 1))
                let rawHref = ns.substring(with: match.range(at: 2))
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
    }
}
