import Foundation
import HNCore
import SwiftSoup

public struct GitHubRepoTarget: Sendable, Equatable {
    public let owner: String
    public let repo: String
    public let branch: String?
}

public struct GitHubReadmePayload: Sendable {
    public let title: String
    public let byline: String?
    public let excerpt: String?
    public let html: String
    public let baseURL: URL
}

/// Detects GitHub repository URLs and fetches ONLY the repository's `README.md`
/// (preferring GitHub's GFM-rendered HTML API with raw Markdown fallback) so HN GitHub links
/// present as crisp, readable documentation without file-browser or sidebar chrome.
public enum GitHubReadmeArchiver {
    private static let nonRepoFirstSegments: Set<String> = [
        "issues", "pulls", "marketplace", "explore", "topics", "trending",
        "collections", "sponsors", "login", "signup", "settings", "notifications",
        "orgs", "organizations", "features", "pricing", "enterprise", "about", "search"
    ]

    public static func parseRepositoryTarget(from url: URL) -> GitHubRepoTarget? {
        guard let host = url.host?.lowercased(),
              host == "github.com" || host == "www.github.com" else {
            return nil
        }
        let segments = url.pathComponents.filter { $0 != "/" }
        guard segments.count >= 2 else { return nil }
        let owner = segments[0]
        let repo = segments[1].hasSuffix(".git") ? String(segments[1].dropLast(4)) : segments[1]
        guard !owner.isEmpty, !repo.isEmpty, !nonRepoFirstSegments.contains(owner.lowercased()) else {
            return nil
        }

        if segments.count == 2 {
            return GitHubRepoTarget(owner: owner, repo: repo, branch: nil)
        }
        if segments.count == 4, segments[2].lowercased() == "tree" {
            return GitHubRepoTarget(owner: owner, repo: repo, branch: segments[3])
        }
        if segments.count >= 5,
           segments[2].lowercased() == "blob",
           segments.last?.lowercased().hasPrefix("readme") == true {
            return GitHubRepoTarget(owner: owner, repo: repo, branch: segments[3])
        }
        return nil
    }

    public static func fetchReadmePayload(
        for target: GitHubRepoTarget,
        session: URLSession,
        settings: DownloadSettings
    ) async -> GitHubReadmePayload? {
        let meta = await fetchRepoMetadata(for: target, session: session, settings: settings)
        let branch = target.branch ?? meta?.defaultBranch ?? "HEAD"
        guard let rawBaseURL = buildEncodedURL(
            host: "raw.githubusercontent.com",
            pathSegments: [target.owner, target.repo, branch],
            trailingSlash: true
        ) else {
            return nil
        }

        let readmeHTML: String?
        if let apiHTML = await fetchRenderedReadmeHTML(for: target, branch: target.branch, session: session, settings: settings) {
            readmeHTML = normalizeGitHubReadmeHTML(apiHTML, target: target, branch: branch)
        } else if let rawMarkdown = await fetchRawReadmeMarkdown(for: target, branch: branch, session: session, settings: settings) {
            readmeHTML = renderMarkdownToHTML(rawMarkdown)
        } else {
            readmeHTML = nil
        }

        guard let readmeHTML, !readmeHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let byline = buildByline(owner: target.owner, meta: meta)
        return GitHubReadmePayload(
            title: "\(target.owner)/\(target.repo)",
            byline: byline,
            excerpt: meta?.description,
            html: readmeHTML,
            baseURL: rawBaseURL
        )
    }

    /// Rewrites relative GitHub README images to `raw.githubusercontent.com` and strips anchor icon clutter.
    public static func normalizeGitHubReadmeHTML(_ html: String, target: GitHubRepoTarget, branch: String) -> String {
        guard let rawBase = buildEncodedURL(host: "raw.githubusercontent.com", pathSegments: [target.owner, target.repo, branch], trailingSlash: true),
              let webBase = buildEncodedURL(host: "github.com", pathSegments: [target.owner, target.repo, "blob", branch], trailingSlash: true),
              let doc = try? SwiftSoup.parseBodyFragment(html) else {
            return html
        }

        _ = try? doc.select("a.anchor, .octicon, svg").remove()

        let images = (try? doc.select("img").array()) ?? []
        for img in images {
            let rawSrc = ((try? img.attr("src")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawSrc.isEmpty, !rawSrc.hasPrefix("http://"), !rawSrc.hasPrefix("https://"), !rawSrc.hasPrefix("data:") else {
                continue
            }
            if rawSrc.hasPrefix("//") {
                _ = try? img.attr("src", "https:\(rawSrc)")
                continue
            }
            let cleanedPath = rawSrc.hasPrefix("/") ? String(rawSrc.dropFirst()) : rawSrc
            if let resolved = URL(string: cleanedPath, relativeTo: rawBase)?.absoluteURL {
                _ = try? img.attr("src", resolved.absoluteString)
            }
        }

        let links = (try? doc.select("a[href]").array()) ?? []
        for link in links {
            let href = ((try? link.attr("href")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !href.isEmpty, !href.hasPrefix("#"), !href.hasPrefix("http://"), !href.hasPrefix("https://"),
                  !href.hasPrefix("mailto:") else { continue }
            if href.hasPrefix("//") {
                _ = try? link.attr("href", "https:\(href)")
                continue
            }
            let lowerHref = href.lowercased()
            if lowerHref.hasPrefix("javascript:") || lowerHref.hasPrefix("data:") || lowerHref.hasPrefix("vbscript:") || lowerHref.hasPrefix("file:") {
                _ = try? link.removeAttr("href")
                continue
            }
            let cleanedPath = href.hasPrefix("/") ? String(href.dropFirst()) : href
            if let resolved = URL(string: cleanedPath, relativeTo: webBase)?.absoluteURL,
               let scheme = resolved.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                _ = try? link.attr("href", resolved.absoluteString)
            } else {
                _ = try? link.removeAttr("href")
            }
        }
        return (try? doc.body()?.html()) ?? html
    }

    /// Lightweight fallback Markdown-to-HTML converter used when GitHub's HTML API is rate-limited.
    public static func renderMarkdownToHTML(_ markdown: String) -> String {
        var htmlLines: [String] = []
        var inCodeBlock = false
        var codeBuffer: [String] = []

        for rawLine in markdown.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCodeBlock {
                    htmlLines.append("<pre><code>\(escapeHTML(codeBuffer.joined(separator: "\n")))</code></pre>")
                    codeBuffer.removeAll()
                }
                inCodeBlock.toggle()
                continue
            }
            if inCodeBlock {
                codeBuffer.append(rawLine)
                continue
            }
            if trimmed.isEmpty { continue }
            htmlLines.append(renderMarkdownLine(trimmed))
        }
        if inCodeBlock && !codeBuffer.isEmpty {
            htmlLines.append("<pre><code>\(escapeHTML(codeBuffer.joined(separator: "\n")))</code></pre>")
        }
        return htmlLines.joined(separator: "\n")
    }
}

private struct GitHubRepoMetadata: Decodable, Sendable {
    let description: String?
    let stargazersCount: Int?
    let language: String?
    let defaultBranch: String?

    enum CodingKeys: String, CodingKey {
        case description
        case stargazersCount = "stargazers_count"
        case language
        case defaultBranch = "default_branch"
    }
}

private extension GitHubReadmeArchiver {
    static func buildEncodedURL(
        host: String,
        pathSegments: [String],
        trailingSlash: Bool = false,
        queryItems: [URLQueryItem]? = nil
    ) -> URL? {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        let encodedSegments = pathSegments.compactMap { $0.addingPercentEncoding(withAllowedCharacters: allowed) }
        guard encodedSegments.count == pathSegments.count else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.percentEncodedPath = "/" + encodedSegments.joined(separator: "/") + (trailingSlash ? "/" : "")
        components.queryItems = queryItems
        return components.url
    }

    static func fetchRepoMetadata(
        for target: GitHubRepoTarget,
        session: URLSession,
        settings: DownloadSettings
    ) async -> GitHubRepoMetadata? {
        guard let url = buildEncodedURL(host: "api.github.com", pathSegments: ["repos", target.owner, target.repo]) else {
            return nil
        }
        let req = makeGitHubRequest(url: url, accept: "application/vnd.github+json", settings: settings)
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else { return nil }
        return try? JSONDecoder().decode(GitHubRepoMetadata.self, from: data)
    }

    static func fetchRenderedReadmeHTML(
        for target: GitHubRepoTarget,
        branch: String?,
        session: URLSession,
        settings: DownloadSettings
    ) async -> String? {
        let query = (branch?.isEmpty == false) ? [URLQueryItem(name: "ref", value: branch)] : nil
        guard let url = buildEncodedURL(
            host: "api.github.com",
            pathSegments: ["repos", target.owner, target.repo, "readme"],
            queryItems: query
        ) else { return nil }
        let req = makeGitHubRequest(url: url, accept: "application/vnd.github.html+json", settings: settings)
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else { return nil }
        return String(bytes: data, encoding: .utf8)
    }

    static func fetchRawReadmeMarkdown(
        for target: GitHubRepoTarget,
        branch: String,
        session: URLSession,
        settings: DownloadSettings
    ) async -> String? {
        for filename in ["README.md", "readme.md", "README.MD", "Readme.md"] {
            guard let url = buildEncodedURL(
                host: "raw.githubusercontent.com",
                pathSegments: [target.owner, target.repo, branch, filename]
            ) else { continue }
            let req = makeGitHubRequest(url: url, accept: "text/plain", settings: settings)
            if let (data, response) = try? await session.data(for: req),
               let http = response as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               let text = String(bytes: data, encoding: .utf8),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
        }
        return nil
    }

    static func makeGitHubRequest(url: URL, accept: String, settings: DownloadSettings) -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(accept, forHTTPHeaderField: "Accept")
        req.setValue("Threadbare-iOS-Reader/1.0", forHTTPHeaderField: "User-Agent")
        req.allowsExpensiveNetworkAccess = !settings.wifiOnly
        req.allowsConstrainedNetworkAccess = !settings.respectLowDataMode
        return req
    }

    static func buildByline(owner: String, meta: GitHubRepoMetadata?) -> String {
        var parts = ["GitHub · \(owner)"]
        if let stars = meta?.stargazersCount, stars > 0 {
            let formatted = stars >= 1_000 ? String(format: "%.1fk", Double(stars) / 1_000.0) : "\(stars)"
            parts.append("★ \(formatted)")
        }
        if let lang = meta?.language, !lang.isEmpty {
            parts.append(lang)
        }
        return parts.joined(separator: " · ")
    }

    static func renderMarkdownLine(_ line: String) -> String {
        if line.hasPrefix("### ") { return "<h3>\(formatInlineMarkdown(String(line.dropFirst(4))))</h3>" }
        if line.hasPrefix("## ") { return "<h2>\(formatInlineMarkdown(String(line.dropFirst(3))))</h2>" }
        if line.hasPrefix("# ") { return "<h1>\(formatInlineMarkdown(String(line.dropFirst(2))))</h1>" }
        if line.hasPrefix("- ") || line.hasPrefix("* ") {
            return "<p>• \(formatInlineMarkdown(String(line.dropFirst(2))))</p>"
        }
        if line.hasPrefix("> ") { return "<blockquote><p>\(formatInlineMarkdown(String(line.dropFirst(2))))</p></blockquote>" }
        return "<p>\(formatInlineMarkdown(line))</p>"
    }

    static func formatInlineMarkdown(_ text: String) -> String {
        var result = escapeHTML(text)
        result = result.replacingOccurrences(
            of: #"!\[([^\]]*)\]\((https?://[^)\s]+)\)"#,
            with: #"<figure><img src="$2" alt="$1" /></figure>"#,
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"\[([^\]]+)\]\((https?://[^)\s]+)\)"#,
            with: #"<a href="$2">$1</a>"#,
            options: .regularExpression
        )
        result = result.replacingOccurrences(of: #"`([^`]+)`"#, with: "<code>$1</code>", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\*\*([^*]+)\*\*"#, with: "<strong>$1</strong>", options: .regularExpression)
        return result
    }

    static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
