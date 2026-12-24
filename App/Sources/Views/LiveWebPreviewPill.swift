import ArticleArchiver
import HNCore
import SwiftUI

/// Subtle floating status pill shown while reading an uncached story in live Web view:
/// displays live download/processing progress and morphs into a tappable "Reader Ready" button once cached.
struct LiveWebPreviewPill: View {
    let isReaderReady: Bool
    let statusText: String
    let onSwitchToReader: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if isReaderReady {
                Button(action: onSwitchToReader) {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.plaintext.fill")
                            .foregroundStyle(.orange)
                        Text("Reader Ready")
                            .font(.subheadline.weight(.semibold))
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Reader Ready")
            } else {
                ProgressView()
                    .controlSize(.mini)
                Text(statusText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.18), radius: 10, x: 0, y: 4)
        .allowsHitTesting(isReaderReady)
    }
}

extension ArticleReaderView {
    static func existingStagedRawHTMLURL(in dir: URL) -> URL? {
        let rawURL = dir.appendingPathComponent("raw.html")
        guard let size = (try? rawURL.resourceValues(forKeys: [.fileSizeKey]).fileSize), size >= 64 else { return nil }
        return rawURL
    }

    static func canShowLiveWebPreview(for story: Story, isOnline: Bool, in dir: URL? = nil) -> Bool {
        guard let url = story.url else { return false }
        if url.pathExtension.lowercased() == "pdf" { return false }
        if SocialPostArchiver.unsupportedPlatformName(for: url) != nil { return false }
        if isOnline { return true }
        if let dir, existingStagedRawHTMLURL(in: dir) != nil { return true }
        return false
    }

    static func existingWebArchiveURL(for archive: ArchivedArticle?, in dir: URL) -> URL? {
        guard let waPath = archive?.webArchivePath else { return nil }
        let fileURL = dir.appendingPathComponent(waPath)
        guard let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize), size >= 64 else { return nil }
        return fileURL
    }

    static func hasVisibleReaderContent(_ raw: String) -> Bool {
        raw.contains("<img") || raw.contains("<video")
            || raw.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines).count >= 15
    }

    static func archiveHasLocalFile(_ archive: ArchivedArticle?, in dir: URL, allowPlainTextFallback: Bool = false) -> Bool {
        guard let archive else { return false }
        let fileManager = FileManager.default
        if let pdf = archive.pdfPath, fileManager.fileExists(atPath: dir.appendingPathComponent(pdf).path) { return true }
        if existingWebArchiveURL(for: archive, in: dir) != nil { return true }
        if let reader = archive.readerHTMLPath, let html = try? String(contentsOf: dir.appendingPathComponent(reader), encoding: .utf8), hasVisibleReaderContent(html) { return true }
        return allowPlainTextFallback && !archive.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
