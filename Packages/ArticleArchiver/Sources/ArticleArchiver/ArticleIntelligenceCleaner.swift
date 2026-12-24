import Foundation
import SwiftSoup

#if canImport(FoundationModels)
import FoundationModels
#endif

public enum IntelligenceAvailability: Sendable, Equatable {
    case available
    case appleIntelligenceNotEnabled
    case modelNotReady
    case deviceNotEligible
    case unsupportedOS

    public var statusLabel: String {
        switch self {
        case .available: "Available On-Device"
        case .appleIntelligenceNotEnabled: "Enable Apple Intelligence in iOS Settings"
        case .modelNotReady: "Downloading On-Device Model..."
        case .deviceNotEligible: "Device Not Eligible"
        case .unsupportedOS: "Requires iOS 26+"
        }
    }

    public var isAvailable: Bool { self == .available }
}

public struct NormalizedEditorialHeader: Sendable, Equatable {
    public let title: String
    public let subtitle: String?
    public let author: String?
}

public struct EditorialImageVerdict: Sendable, Equatable {
    public let keepAsEditorialImage: Bool
    public let altText: String?
}

public struct VideoSummaryResult: Sendable, Equatable {
    public let summary: String
    public let keyTakeaways: [String]
}

/// 100% on-device Apple Intelligence (`FoundationModels`) hybrid editorial cleaner.
/// Never rewrites article prose (zero hallucination risk) — strictly acts as:
/// 1. Junk-block index classifier (prunes newsletter nags, related-post blocks, author promos)
/// 2. Uniform editorial header normalizer (clean title, deck/subtitle, byline)
/// 3. iOS 27 multimodal image classifier & VoiceOver alt-text generator (`Attachment(imageURL:)`)
public enum ArticleIntelligenceCleaner {
    private static let suspiciousKeywords = [
        "subscribe", "newsletter", "sign up", "follow us", "share this", "related",
        "read more", "recommended", "cookie", "privacy policy", "sponsor", "advertisement",
        "copyright", "all rights reserved", "table of contents", "join our", "listen to this"
    ]

    public static var availability: IntelligenceAvailability {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return .available
            case let .unavailable(reason):
                switch reason {
                case .appleIntelligenceNotEnabled: return .appleIntelligenceNotEnabled
                case .modelNotReady: return .modelNotReady
                case .deviceNotEligible: return .deviceNotEligible
                @unknown default: return .deviceNotEligible
                }
            }
        }
        #endif
        return .unsupportedOS
    }

    /// Selects borderline top-level blocks (leading/trailing blocks + short promo-like blocks)
    /// and returns only the indices classified as non-article junk to remove verbatim.
    public static func pruneJunkBlocks(in doc: Document) async {
        #if canImport(FoundationModels)
        guard #available(iOS 26.0, *), availability == .available, !Task.isCancelled else { return }
        guard let body = doc.body() else { return }

        var container = body
        while container.children().size() == 1,
              let onlyChild = container.children().first(),
              ["div", "section", "article"].contains(onlyChild.tagName().lowercased()),
              !onlyChild.hasClass("tb-card"),
              !onlyChild.hasClass("tb-embed") {
            container = onlyChild
        }

        let children = container.children().array()
        guard children.count >= 4 else { return }

        let candidates = selectCandidateBlocks(from: children)
        guard !candidates.isEmpty else { return }

        let numberedSnippets = candidates.map { item in
            "[\(item.index)] <\(item.tag)>: \(item.snippet)"
        }.joined(separator: "\n")

        let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
        let session = LanguageModelSession(
            model: model,
            instructions: Instructions(
                """
                You are an editorial HTML cleaner. Given numbered HTML blocks from an extracted web article,
                return ONLY the integer indices of non-article junk blocks: newsletter signup prompts,
                "Related Posts" / "Read Next" lists, share/social buttons, cookie/paywall notices,
                navigation breadcrumbs, or generic author marketing bios.
                NEVER flag real article paragraphs, quotes, code snippets, headings, or figures.
                When in doubt, keep the block.
                """
            )
        )

        let prompt = """
        Identify junk block indices to remove from these candidate blocks (return empty array if all are real article content):
        \(numberedSnippets)
        """

        guard let response = try? await session.respond(to: prompt, generating: JunkBlockClassification.self) else {
            return
        }

        let validCandidateIndices = Set(candidates.map(\.index))
        let indicesToRemove = Set(response.content.junkBlockIndices)
            .intersection(validCandidateIndices)
            .sorted(by: >)

        for idx in indicesToRemove where idx >= 0 && idx < children.count {
            try? children[idx].remove()
        }
        #endif
    }

    /// Produces a clean, uniform Apple News-style editorial header when raw page metadata is noisy or missing.
    public static func normalizeHeaderMetadata(
        rawTitle: String,
        existingByline: String?,
        existingExcerpt: String?,
        bodyPlainText: String
    ) async -> NormalizedEditorialHeader {
        let fallback = NormalizedEditorialHeader(
            title: rawTitle,
            subtitle: existingExcerpt,
            author: existingByline
        )
        #if canImport(FoundationModels)
        guard #available(iOS 26.0, *), availability == .available, !Task.isCancelled else { return fallback }

        let headSample = String(bodyPlainText.prefix(1_600))
        guard headSample.count >= 120 else { return fallback }

        let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
        let session = LanguageModelSession(
            model: model,
            instructions: Instructions(
                """
                Extract uniform editorial header metadata strictly from the provided text.
                - cleanTitle: Remove trailing site names (e.g. " | TechBlog", " - Medium"), keep exact article headline.
                - subtitle: One crisp sentence deck/summary (max 140 chars), or omit if unnecessary.
                - author: Clean author name only (no "By " prefix or dates), or omit if not clearly stated. Never output "nil" or "none".
                Never invent facts not present in the input.
                """
            )
        )

        let prompt = """
        Raw title: \(rawTitle)
        Existing byline: \(existingByline ?? "")
        Existing excerpt: \(existingExcerpt ?? "")
        Article opening text:
        \(headSample)
        """

        guard let response = try? await session.respond(to: prompt, generating: EditorialHeaderResponse.self) else {
            return fallback
        }

        let rawCleanTitle = response.content.cleanTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxReasonableTitleLength = max(rawTitle.count + 20, 160)
        let finalTitle = (!rawCleanTitle.isEmpty && rawCleanTitle.count <= maxReasonableTitleLength) ? rawCleanTitle : rawTitle
        let cleanSubtitle = sanitizeOptionalField(response.content.subtitle)
        let cleanAuthor = sanitizeOptionalField(response.content.author)

        return NormalizedEditorialHeader(
            title: finalTitle,
            subtitle: cleanSubtitle ?? sanitizeOptionalField(existingExcerpt),
            author: cleanAuthor ?? sanitizeOptionalField(existingByline)
        )
        #else
        return fallback
        #endif
    }

    private static func sanitizeOptionalField(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        let sentinels: Set<String> = ["nil", "null", "none", "n/a", "na", "unknown", "undefined", "none stated"]
        return sentinels.contains(trimmed.lowercased()) ? nil : trimmed
    }

    /// Uses iOS 27 multimodal `Attachment(imageURL:)` on-device to reject promo banners/icons
    /// and generate concise VoiceOver alt-text descriptions when missing.
    public static func classifyAndDescribeImage(
        at fileURL: URL,
        existingAlt: String?
    ) async -> EditorialImageVerdict {
        let trimmedAlt = existingAlt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultVerdict = EditorialImageVerdict(
            keepAsEditorialImage: true,
            altText: trimmedAlt?.isEmpty == false ? trimmedAlt : nil
        )
        #if canImport(FoundationModels) && compiler(>=6.4)
        guard #available(iOS 27.0, *), availability == .available, !Task.isCancelled else { return defaultVerdict }

        let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
        let session = LanguageModelSession(
            model: model,
            instructions: Instructions(
                """
                Evaluate an image extracted from a web article.
                Set keepAsEditorialImage = false if it is an ad banner, newsletter promo graphic,
                social-share button graphic, website logo, reporter headshot / author avatar portrait, or generic UI icon.
                Set keepAsEditorialImage = true for all news/article photos, charts, diagrams, screenshots, illustrations, and artwork.
                Provide a concise, objective one-sentence altText description suitable for VoiceOver.
                """
            )
        )

        guard let response = try? await session.respond(generating: ImageEditorialResponse.self, prompt: {
            Attachment(imageURL: fileURL)
            "Classify whether this image is real editorial content and provide concise alt text."
        }) else {
            return defaultVerdict
        }

        let generatedAlt = response.content.conciseAltText.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalAlt = (trimmedAlt?.isEmpty == false ? trimmedAlt : nil) ?? (generatedAlt.isEmpty ? nil : generatedAlt)
        return EditorialImageVerdict(
            keepAsEditorialImage: response.content.keepAsEditorialImage,
            altText: finalAlt
        )
        #else
        return defaultVerdict
        #endif
    }

    /// Summarizes a YouTube video's title, description, and optional transcript 100% on-device
    /// so offline readers still get concise takeaways even when video playback isn't available offline.
    public static func summarizeVideo(
        title: String,
        channel: String?,
        description: String?,
        transcriptExcerpt: String?
    ) async -> VideoSummaryResult? {
        #if canImport(FoundationModels)
        guard #available(iOS 26.0, *), availability == .available, !Task.isCancelled else { return nil }
        let descSample = String((description ?? "").prefix(1_400)).trimmingCharacters(in: .whitespacesAndNewlines)
        let transcriptSample = String((transcriptExcerpt ?? "").prefix(2_400)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard descSample.count >= 40 || transcriptSample.count >= 80 else { return nil }

        let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
        let session = LanguageModelSession(
            model: model,
            instructions: Instructions(
                """
                Summarize this YouTube video strictly from the provided title, description, and transcript excerpt.
                - summary: 2 concise sentences explaining what the video covers.
                - keyTakeaways: 3 to 5 crisp, concrete bullet points from the content (no speculation).
                """
            )
        )
        let prompt = """
        Video Title: \(title)
        Channel: \(channel ?? "Unknown")
        Description:
        \(descSample)
        Transcript Excerpt:
        \(transcriptSample)
        """
        guard let response = try? await session.respond(to: prompt, generating: VideoSummaryResponse.self) else {
            return nil
        }
        let cleanSummary = response.content.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTakeaways = response.content.keyTakeaways
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleanSummary.isEmpty else { return nil }
        return VideoSummaryResult(summary: cleanSummary, keyTakeaways: Array(cleanTakeaways.prefix(5)))
        #else
        return nil
        #endif
    }

    private static let protectedCandidateTags: Set<String> = [
        "h1", "h2", "h3", "h4", "h5", "h6", "pre", "code", "blockquote", "table", "figure", "video"
    ]

    static func selectCandidateBlocks(from elements: [Element]) -> [CandidateBlock] {
        var result: [CandidateBlock] = []
        let total = elements.count

        for (index, element) in elements.enumerated() {
            let tag = element.tagName().lowercased()
            guard !protectedCandidateTags.contains(tag),
                  !element.hasClass("tb-embed"),
                  !element.hasClass("tb-card") else { continue }
            let text = ((try? element.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count <= 320 else { continue }
            let hasProtectedDescendant = ((try? element.select("img, video, pre, code, blockquote, table, .tb-embed, .tb-card").isEmpty()) == false)
            guard !hasProtectedDescendant else { continue }

            let isEdgeBlock = index < 4 || index >= total - 5
            let lower = text.lowercased()
            let hasSuspiciousKeyword = suspiciousKeywords.contains { lower.contains($0) }

            if isEdgeBlock || hasSuspiciousKeyword {
                let snippet = String(text.prefix(160))
                result.append(CandidateBlock(index: index, tag: tag, snippet: snippet))
            }
            if result.count >= 12 { break }
        }
        return result
    }
}

struct CandidateBlock: Sendable {
    let index: Int
    let tag: String
    let snippet: String
}

#if canImport(FoundationModels)
@available(iOS 26.0, *)
@Generable
private struct JunkBlockClassification {
    @Guide(description: "Integer indices of non-article junk blocks to strip; empty if none.")
    var junkBlockIndices: [Int]
}

@available(iOS 26.0, *)
@Generable
private struct EditorialHeaderResponse {
    @Guide(description: "Clean article headline without trailing website branding.")
    var cleanTitle: String
    @Guide(description: "Optional concise one-sentence subtitle or deck, max 140 characters.")
    var subtitle: String?
    @Guide(description: "Clean author name without 'By' prefix, or nil if unknown.")
    var author: String?
}

@available(iOS 26.0, *)
@Generable
private struct VideoSummaryResponse {
    @Guide(description: "Two concise sentences summarizing what the video covers.")
    var summary: String
    @Guide(description: "Three to five crisp bullet-point takeaways strictly from the video description or transcript.")
    var keyTakeaways: [String]
}

#if compiler(>=6.4)
@available(iOS 27.0, *)
@Generable
private struct ImageEditorialResponse {
    @Guide(description: "True if this is an editorial photo, diagram, chart, or screenshot; false if an ad, logo, or UI icon.")
    var keepAsEditorialImage: Bool
    @Guide(description: "Concise one-sentence objective VoiceOver description of the image.")
    var conciseAltText: String
}
#endif
#endif
