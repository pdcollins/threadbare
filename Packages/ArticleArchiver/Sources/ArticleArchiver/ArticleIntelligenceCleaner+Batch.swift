import Foundation
import ImageIO
import SwiftSoup

#if canImport(FoundationModels)
import FoundationModels
#endif

public extension ArticleIntelligenceCleaner {
    /// Fast heuristic gate: returns `false` when Readability already produced a clean headline,
    /// author byline, and concise deck/excerpt so we avoid unnecessary on-device LLM inference.
    static func needsHeaderNormalization(
        rawTitle: String,
        existingByline: String?,
        existingExcerpt: String?
    ) -> Bool {
        let trimmedTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTitle.isEmpty || trimmedTitle.count > 140 { return true }
        let brandSeparators = [" | ", " - ", " – ", " — ", " :: ", " · "]
        if brandSeparators.contains(where: { trimmedTitle.contains($0) }) { return true }

        let byline = existingByline?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if byline.isEmpty || byline.count > 60 { return true }
        let lowerByline = byline.lowercased()
        if lowerByline.hasPrefix("by ") || lowerByline.contains("updated") || byline.contains(where: \.isNumber) {
            return true
        }

        let excerpt = existingExcerpt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if excerpt.isEmpty || excerpt.count > 160 { return true }
        let lowerExcerpt = excerpt.lowercased()
        let promoPrefixes = ["subscribe", "sign up", "follow us", "read more", "newsletter"]
        if promoPrefixes.contains(where: { lowerExcerpt.hasPrefix($0) }) { return true }

        return false
    }

    /// Fast header-only `ImageIO` gate: skips expensive multimodal VLM classification for large
    /// editorial photos/diagrams that already have a `<figcaption>` or descriptive `alt` text.
    static func shouldClassifyImageWithModel(
        at fileURL: URL,
        existingAlt: String?,
        hasCaption: Bool
    ) -> Bool {
        let trimmedAlt = existingAlt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard hasCaption || trimmedAlt.count >= 15 else { return true }
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            return true
        }
        let aspect = Double(width) / Double(height)
        let isLargeEditorial = width >= 600 && height >= 350 && (0.45...3.0).contains(aspect)
        return !isLargeEditorial
    }

    /// Combined single-session editorial pass: merges junk-block classification and header
    /// normalization into ONE `LanguageModelSession` call when both are needed, or skips either/both
    /// when heuristics show no cleanup is necessary.
    static func cleanArticleEditorial(
        in doc: Document,
        rawTitle: String,
        existingByline: String?,
        existingExcerpt: String?,
        bodyPlainText: String
    ) async -> NormalizedEditorialHeader {
        let fallback = NormalizedEditorialHeader(
            title: rawTitle,
            subtitle: sanitizeOptionalField(existingExcerpt),
            author: sanitizeOptionalField(existingByline)
        )
        #if canImport(FoundationModels)
        guard #available(iOS 26.0, *), availability == .available, !Task.isCancelled else { return fallback }

        let children = unwrappedContentChildren(in: doc)
        let candidates = children.count >= 4 ? selectCandidateBlocks(from: children) : []
        let shouldNormalize = needsHeaderNormalization(
            rawTitle: rawTitle,
            existingByline: existingByline,
            existingExcerpt: existingExcerpt
        ) && bodyPlainText.count >= 120

        if candidates.isEmpty && !shouldNormalize {
            return fallback
        }
        if !candidates.isEmpty && !shouldNormalize {
            await pruneJunkBlocks(in: doc)
            return fallback
        }
        if candidates.isEmpty && shouldNormalize {
            return await normalizeHeaderMetadata(
                rawTitle: rawTitle,
                existingByline: existingByline,
                existingExcerpt: existingExcerpt,
                bodyPlainText: bodyPlainText
            )
        }

        return await runCombinedEditorialSession(
            children: children,
            candidates: candidates,
            rawTitle: rawTitle,
            existingByline: existingByline,
            existingExcerpt: existingExcerpt,
            bodyPlainText: bodyPlainText,
            fallback: fallback
        )
        #else
        return fallback
        #endif
    }
}

private extension ArticleIntelligenceCleaner {
    static func unwrappedContentChildren(in doc: Document) -> [Element] {
        guard let body = doc.body() else { return [] }
        var container = body
        while container.children().size() == 1,
              let onlyChild = container.children().first(),
              ["div", "section", "article"].contains(onlyChild.tagName().lowercased()),
              !onlyChild.hasClass("tb-card"),
              !onlyChild.hasClass("tb-embed") {
            container = onlyChild
        }
        return container.children().array()
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, *)
    // swiftlint:disable:next function_parameter_count
    static func runCombinedEditorialSession(
        children: [Element],
        candidates: [CandidateBlock],
        rawTitle: String,
        existingByline: String?,
        existingExcerpt: String?,
        bodyPlainText: String,
        fallback: NormalizedEditorialHeader
    ) async -> NormalizedEditorialHeader {
        let numberedSnippets = candidates.map { "[\($0.index)] <\($0.tag)>: \($0.snippet)" }.joined(separator: "\n")
        let headSample = String(bodyPlainText.prefix(1_400))
        let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
        let session = LanguageModelSession(
            model: model,
            instructions: Instructions(
                """
                You are an editorial HTML cleaner. Do two tasks strictly from the provided input:
                1. junkBlockIndices: Return ONLY integer indices of non-article junk blocks (newsletter nags,
                   related posts, share buttons, cookie notices, nav breadcrumbs, promo bios). Keep all real prose,
                   headings, quotes, code, and figures. When in doubt, keep the block.
                2. Header metadata: cleanTitle (strip trailing site names like " | Blog", keep exact headline),
                   subtitle (one crisp sentence max 140 chars, or omit), author (clean name without "By " or dates,
                   or omit; never output "nil" or "none"). Never invent facts.
                """
            )
        )
        let prompt = """
        Raw title: \(rawTitle)
        Existing byline: \(existingByline ?? "")
        Existing excerpt: \(existingExcerpt ?? "")
        Article opening text:
        \(headSample)

        Candidate blocks to evaluate for junk removal:
        \(numberedSnippets)
        """
        guard let response = try? await session.respond(to: prompt, generating: CombinedEditorialResponse.self) else {
            return fallback
        }
        let validIndices = Set(candidates.map(\.index))
        let toRemove = Set(response.content.junkBlockIndices).intersection(validIndices).sorted(by: >)
        for idx in toRemove where idx >= 0 && idx < children.count {
            try? children[idx].remove()
        }
        let rawCleanTitle = response.content.cleanTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxReasonableLen = max(rawTitle.count + 20, 160)
        let finalTitle = (!rawCleanTitle.isEmpty && rawCleanTitle.count <= maxReasonableLen) ? rawCleanTitle : rawTitle
        return NormalizedEditorialHeader(
            title: finalTitle,
            subtitle: sanitizeOptionalField(response.content.subtitle) ?? fallback.subtitle,
            author: sanitizeOptionalField(response.content.author) ?? fallback.author
        )
    }
    #endif
}

#if canImport(FoundationModels)
@available(iOS 26.0, *)
@Generable
private struct CombinedEditorialResponse {
    @Guide(description: "Integer indices of non-article junk blocks to remove; empty if none.")
    var junkBlockIndices: [Int]
    @Guide(description: "Clean article headline without trailing website branding.")
    var cleanTitle: String
    @Guide(description: "Optional concise one-sentence subtitle or deck, max 140 characters.")
    var subtitle: String?
    @Guide(description: "Clean author name without 'By' prefix, or nil if unknown.")
    var author: String?
}
#endif
