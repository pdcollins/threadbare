import Foundation
import HNCore
import SwiftSoup

public enum SharedChatProvider: String, Sendable, Equatable {
    case claude = "Claude"
    case chatGPT = "ChatGPT"
}

public struct SharedChatTarget: Sendable, Equatable {
    public let provider: SharedChatProvider
    public let shareID: String
    public let originalURL: URL
}

public struct SharedChatMessage: Sendable, Equatable {
    public let isUser: Bool
    public let speakerName: String
    public let markdownText: String
    public let thinkingSummary: String?
}

public struct SharedChatPayload: Sendable {
    public let title: String
    public let byline: String?
    public let excerpt: String?
    public let html: String
    public let plainText: String
    public let baseURL: URL
}

/// First-class offline archiver for publicly shared AI assistant conversations (Claude, ChatGPT).
/// Fetches structured conversation payloads directly so shared chats render as clean, themed
/// multi-turn transcripts instead of blank SPA shells.
public enum SharedChatArchiver {
    public static func parseTarget(from url: URL) -> SharedChatTarget? {
        guard let host = url.host?.lowercased() else { return nil }
        let segments = url.pathComponents.filter { $0 != "/" }

        if host == "claude.ai" || host == "www.claude.ai",
           segments.count >= 2,
           segments[0].lowercased() == "share",
           isValidShareID(segments[1]) {
            return SharedChatTarget(provider: .claude, shareID: segments[1], originalURL: url)
        }

        if host == "chatgpt.com" || host == "www.chatgpt.com" || host == "chat.openai.com",
           segments.count >= 2,
           segments[0].lowercased() == "share",
           isValidShareID(segments[1]) {
            return SharedChatTarget(provider: .chatGPT, shareID: segments[1], originalURL: url)
        }
        return nil
    }

    private static func isValidShareID(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 128 && value.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    public static func fetchPayload(
        for target: SharedChatTarget,
        fallbackTitle: String,
        session: URLSession,
        settings: DownloadSettings
    ) async -> SharedChatPayload? {
        switch target.provider {
        case .claude:
            return await fetchClaudeShare(target: target, fallbackTitle: fallbackTitle, session: session, settings: settings)
        case .chatGPT:
            return await fetchChatGPTShare(target: target, fallbackTitle: fallbackTitle, session: session, settings: settings)
        }
    }

    public static func parseClaudeSnapshotJSON(
        _ data: Data,
        fallbackTitle: String,
        baseURL: URL
    ) -> SharedChatPayload? {
        guard let snapshot = try? JSONDecoder().decode(ClaudeSnapshotResponse.self, from: data) else {
            return nil
        }
        let creatorName = snapshot.creator?.fullName ?? snapshot.createdBy
        let userLabel = (creatorName?.isEmpty == false) ? creatorName! : "User"

        var messages: [SharedChatMessage] = []
        for raw in snapshot.chatMessages {
            let isUser = raw.sender.lowercased() == "human" || raw.sender.lowercased() == "user"
            let speaker = isUser ? userLabel : "Claude"
            let extracted = extractClaudeBlocks(from: raw)
            guard !extracted.text.isEmpty || extracted.thinking != nil else { continue }
            messages.append(SharedChatMessage(
                isUser: isUser,
                speakerName: speaker,
                markdownText: extracted.text,
                thinkingSummary: extracted.thinking
            ))
        }
        guard !messages.isEmpty else { return nil }

        let title = (snapshot.snapshotName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? snapshot.snapshotName!.trimmingCharacters(in: .whitespacesAndNewlines)
            : fallbackTitle
        let byline = buildByline(provider: .claude, creator: creatorName, turnCount: messages.count)
        let firstPrompt = messages.first(where: \.isUser)?.markdownText.trimmingCharacters(in: .whitespacesAndNewlines)
        let excerpt = firstPrompt.map { String($0.prefix(140)) }
        return buildPayload(
            title: title,
            byline: byline,
            excerpt: excerpt,
            messages: messages,
            baseURL: baseURL
        )
    }

    public static func parseChatGPTShareHTML(
        _ html: String,
        fallbackTitle: String,
        baseURL: URL
    ) -> SharedChatPayload? {
        // Attempt structured `__NEXT_DATA__` extraction first
        if let doc = try? SwiftSoup.parse(html, baseURL.absoluteString),
           let nextDataText = try? doc.select("script#__NEXT_DATA__").first()?.data(),
           let data = nextDataText.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let props = json["props"] as? [String: Any],
           let pageProps = props["pageProps"] as? [String: Any],
           let serverResponse = pageProps["serverResponse"] as? [String: Any],
           let responseData = serverResponse["data"] as? [String: Any],
           let linear = responseData["linear_conversation"] as? [[String: Any]] {
            var messages: [SharedChatMessage] = []
            for node in linear {
                guard let message = node["message"] as? [String: Any],
                      let author = message["author"] as? [String: Any],
                      let role = author["role"] as? String,
                      role == "user" || role == "assistant",
                      let content = message["content"] as? [String: Any],
                      let parts = content["parts"] as? [Any] else { continue }
                let text = parts.compactMap { $0 as? String }
                    .joined(separator: "\n\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                messages.append(SharedChatMessage(
                    isUser: role == "user",
                    speakerName: role == "user" ? "User" : "ChatGPT",
                    markdownText: text,
                    thinkingSummary: nil
                ))
            }
            if !messages.isEmpty {
                let title = (responseData["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedTitle = (title?.isEmpty == false) ? title! : fallbackTitle
                let byline = buildByline(provider: .chatGPT, creator: nil, turnCount: messages.count)
                let excerpt = messages.first(where: \.isUser).map { String($0.markdownText.prefix(140)) }
                return buildPayload(
                    title: resolvedTitle,
                    byline: byline,
                    excerpt: excerpt,
                    messages: messages,
                    baseURL: baseURL
                )
            }
        }
        return nil
    }

    public static func renderTranscriptHTML(messages: [SharedChatMessage]) -> String {
        var blocks: [String] = ["<div class=\"tb-chat-thread\">"]
        for message in messages {
            let roleClass = message.isUser ? "tb-chat-human" : "tb-chat-assistant"
            let safeSpeaker = escapeHTML(message.speakerName)
            var turnHTML = """
            <section class="tb-card tb-chat-turn \(roleClass)">
              <div class="tb-chat-header">
                <span class="tb-chat-role">\(safeSpeaker)</span>
              </div>
            """
            if let thinking = message.thinkingSummary, !thinking.isEmpty {
                turnHTML += """
                  <div class="tb-chat-thinking">\(escapeHTML(thinking))</div>
                """
            }
            if !message.markdownText.isEmpty {
                let bodyHTML = GitHubReadmeArchiver.renderMarkdownToHTML(message.markdownText)
                turnHTML += """
                  <div class="tb-chat-body">\(bodyHTML)</div>
                """
            }
            turnHTML += "\n</section>"
            blocks.append(turnHTML)
        }
        blocks.append("</div>")
        return blocks.joined(separator: "\n")
    }
}

private struct ClaudeSnapshotCreator: Decodable, Sendable {
    let fullName: String?
    enum CodingKeys: String, CodingKey { case fullName = "full_name" }
}

private struct ClaudeContentBlock: Decodable, Sendable {
    let type: String?
    let text: String?
    let thinking: String?
    let name: String?
}

private struct ClaudeSnapshotMessage: Decodable, Sendable {
    let sender: String
    let text: String?
    let content: [ClaudeContentBlock]?
}

private struct ClaudeSnapshotResponse: Decodable, Sendable {
    let snapshotName: String?
    let createdBy: String?
    let creator: ClaudeSnapshotCreator?
    let chatMessages: [ClaudeSnapshotMessage]

    enum CodingKeys: String, CodingKey {
        case snapshotName = "snapshot_name"
        case createdBy = "created_by"
        case creator
        case chatMessages = "chat_messages"
    }
}

private extension SharedChatArchiver {
    static func fetchClaudeShare(
        target: SharedChatTarget,
        fallbackTitle: String,
        session: URLSession,
        settings: DownloadSettings
    ) async -> SharedChatPayload? {
        guard isValidShareID(target.shareID),
              let apiURL = URL(string: "https://claude.ai/api/chat_snapshots/\(target.shareID)?rendering_mode=messages&render_all_tools=true") else {
            return nil
        }
        var request = URLRequest(url: apiURL, timeoutInterval: 18)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.allowsExpensiveNetworkAccess = !settings.wifiOnly
        request.allowsConstrainedNetworkAccess = !settings.respectLowDataMode

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }
        return parseClaudeSnapshotJSON(data, fallbackTitle: fallbackTitle, baseURL: target.originalURL)
    }

    static func fetchChatGPTShare(
        target: SharedChatTarget,
        fallbackTitle: String,
        session: URLSession,
        settings: DownloadSettings
    ) async -> SharedChatPayload? {
        var fetchURL = target.originalURL
        if fetchURL.scheme?.lowercased() == "http",
           var comps = URLComponents(url: fetchURL, resolvingAgainstBaseURL: false) {
            comps.scheme = "https"
            if let upgraded = comps.url { fetchURL = upgraded }
        }
        var request = URLRequest(url: fetchURL, timeoutInterval: 18)
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.allowsExpensiveNetworkAccess = !settings.wifiOnly
        request.allowsConstrainedNetworkAccess = !settings.respectLowDataMode

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let html = String(bytes: data, encoding: .utf8) else {
            return nil
        }
        return parseChatGPTShareHTML(html, fallbackTitle: fallbackTitle, baseURL: target.originalURL)
    }

    static func extractClaudeBlocks(from message: ClaudeSnapshotMessage) -> (text: String, thinking: String?) {
        var textParts: [String] = []
        var thinkingParts: [String] = []

        if let blocks = message.content, !blocks.isEmpty {
            for block in blocks {
                let kind = block.type?.lowercased() ?? "text"
                if kind == "thinking", let thought = block.thinking?.trimmingCharacters(in: .whitespacesAndNewlines), !thought.isEmpty {
                    thinkingParts.append(thought)
                } else if kind == "tool_use", let toolName = block.name, !toolName.isEmpty {
                    textParts.append("*Used tool: `\(toolName)`*")
                } else if let text = block.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    textParts.append(text)
                }
            }
        }
        if textParts.isEmpty, let legacy = message.text?.trimmingCharacters(in: .whitespacesAndNewlines), !legacy.isEmpty {
            textParts.append(legacy)
        }
        let combinedThinking = thinkingParts.isEmpty ? nil : thinkingParts.joined(separator: "\n")
        return (textParts.joined(separator: "\n\n"), combinedThinking)
    }

    static func buildByline(provider: SharedChatProvider, creator: String?, turnCount: Int) -> String {
        var parts = ["Shared \(provider.rawValue) Chat"]
        if let creator, !creator.isEmpty {
            parts.append("by \(creator)")
        }
        parts.append("\(turnCount) \(turnCount == 1 ? "message" : "messages")")
        return parts.joined(separator: " · ")
    }

    static func buildPayload(
        title: String,
        byline: String?,
        excerpt: String?,
        messages: [SharedChatMessage],
        baseURL: URL
    ) -> SharedChatPayload {
        let html = renderTranscriptHTML(messages: messages)
        let plainText = messages.map { "\($0.speakerName): \($0.markdownText)" }.joined(separator: "\n\n")
        return SharedChatPayload(
            title: title,
            byline: byline,
            excerpt: excerpt,
            html: html,
            plainText: plainText,
            baseURL: baseURL
        )
    }

    static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
