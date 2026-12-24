import Foundation
import HNCore
import SwiftSoup

struct StagedVideoDownloadResult: Sendable {
    let videoFilesByURL: [String: String]
    let posterFilesByURL: [String: String]
    let totalBytes: Int64
}

extension ArticleArchiver {
    /// Extracts up to 3 direct HTML5 `<video>` sources (`.mp4`, `.m4v`, `.mov`, `.webm`) and optional posters,
    /// including `.tb-video-slot` placeholders emitted by specialized archivers (e.g. X posts with videos).
    static func extractDirectVideoTargets(from html: String, baseURL: URL) -> [(videoURL: URL, posterURL: URL?)] {
        guard let doc = try? SwiftSoup.parse(html, baseURL.absoluteString) else { return [] }
        var seen = Set<String>()
        var results: [(URL, URL?)] = []
        for video in ((try? doc.select("video").array()) ?? []) where results.count < 3 {
            guard let videoURL = ArticleHTMLPreprocessor.extractDirectVideoSourceURL(from: video, baseURL: baseURL),
                  let scheme = videoURL.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  seen.insert(videoURL.absoluteString).inserted else { continue }
            let rawPoster = ((try? video.attr("poster")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let posterURL = rawPoster.isEmpty ? nil : URL(string: rawPoster, relativeTo: baseURL)?.absoluteURL
            results.append((videoURL, posterURL))
        }
        for slot in ((try? doc.select(".tb-video-slot a.tb-embed-link").array()) ?? []) where results.count < 3 {
            let rawHref = ((try? slot.attr("href")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let videoURL = URL(string: rawHref, relativeTo: baseURL)?.absoluteURL,
                  let scheme = videoURL.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  seen.insert(videoURL.absoluteString).inserted else { continue }
            let rawPoster = ((try? slot.attr("title")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let posterURL = rawPoster.isEmpty ? nil : URL(string: rawPoster, relativeTo: baseURL)?.absoluteURL
            results.append((videoURL, posterURL))
        }
        return results
    }

    func downloadStagedVideos(
        from html: String,
        baseURL: URL,
        storyID: Int,
        settings: DownloadSettings
    ) async -> StagedVideoDownloadResult {
        guard settings.enableOfflineVideoDownloads else {
            return StagedVideoDownloadResult(videoFilesByURL: [:], posterFilesByURL: [:], totalBytes: 0)
        }
        let targets = Self.extractDirectVideoTargets(from: html, baseURL: baseURL)
        guard !targets.isEmpty else {
            return StagedVideoDownloadResult(videoFilesByURL: [:], posterFilesByURL: [:], totalBytes: 0)
        }

        var videoFiles: [String: String] = [:]
        var posterFiles: [String: String] = [:]
        var totalBytes: Int64 = 0

        for (index, target) in targets.enumerated() {
            guard let videoAsset = await downloadDirectVideo(
                url: target.videoURL,
                storyID: storyID,
                stem: "vid_\(index)",
                settings: settings
            ) else { continue }
            videoFiles[target.videoURL.absoluteString] = videoAsset.filename
            totalBytes += videoAsset.bytes

            if let posterURL = target.posterURL,
               let poster = await downloadBestImage(
                   candidates: [posterURL],
                   storyID: storyID,
                   stem: "vid_poster_\(index)",
                   settings: settings
               ) {
                posterFiles[posterURL.absoluteString] = poster.fileURL.lastPathComponent
                totalBytes += poster.bytes
            }
        }
        return StagedVideoDownloadResult(videoFilesByURL: videoFiles, posterFilesByURL: posterFiles, totalBytes: totalBytes)
    }

    func downloadDirectVideo(
        url: URL,
        storyID: Int,
        stem: String,
        settings: DownloadSettings
    ) async -> (filename: String, bytes: Int64)? {
        guard !Task.isCancelled,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        let sanitizedURL = URLSanitizer.sanitize(url)
        var headTarget = sanitizedURL
        if headTarget.scheme?.lowercased() == "http",
           var comps = URLComponents(url: headTarget, resolvingAgainstBaseURL: false) {
            comps.scheme = "https"
            if let upgraded = comps.url { headTarget = upgraded }
        }
        let headReq = makeRequest(url: headTarget, settings: settings, timeout: 10, method: "HEAD")
        if let (_, headResp) = try? await session.data(for: headReq),
           let httpHead = headResp as? HTTPURLResponse,
           httpHead.expectedContentLength > 0,
           httpHead.expectedContentLength > settings.maxVideoBytes {
            return nil
        }

        guard let fetch = try? await fetchDataWithHTTPSUpgrade(
            url: sanitizedURL,
            settings: settings,
            timeout: 30,
            maxBytes: settings.maxVideoBytes
        ),
              let http = fetch.response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              fetch.data.count >= 4_096,
              Int64(fetch.data.count) <= settings.maxVideoBytes else {
            return nil
        }
        let ext = Self.videoFileExtension(mimeType: http.mimeType, url: fetch.resolvedURL)
        let filename = "\(stem).\(ext)"
        guard (try? await fileStore.writeFile(fetch.data, storyID: storyID, filename: filename)) != nil else {
            return nil
        }
        return (filename, Int64(fetch.data.count))
    }

    static func videoFileExtension(mimeType: String?, url: URL) -> String {
        switch mimeType?.lowercased() {
        case "video/mp4": return "mp4"
        case "video/webm": return "webm"
        case "video/quicktime": return "mov"
        case "video/x-m4v": return "m4v"
        default:
            let ext = url.pathExtension.lowercased()
            return ["mp4", "m4v", "mov", "webm"].contains(ext) ? ext : "mp4"
        }
    }

    static func videoMIMEType(for filename: String) -> String {
        switch URL(fileURLWithPath: filename).pathExtension.lowercased() {
        case "webm": return "video/webm"
        case "mov": return "video/quicktime"
        case "m4v": return "video/x-m4v"
        default: return "video/mp4"
        }
    }

    /// Replaces `.tb-video-slot` elements with native inline `<video controls playsinline>` players
    /// whenever the local video file was downloaded, and returns the filenames kept in the DOM.
    static func materializeLocalVideoSlots(
        in doc: Document,
        videoFilesByURL: [String: String],
        posterFilesByURL: [String: String],
        directory: URL
    ) -> Set<String> {
        var keptFiles = Set<String>()
        guard let slots = try? doc.select(".tb-video-slot").array(), !slots.isEmpty else { return keptFiles }
        let fileManager = FileManager.default

        for slot in slots {
            guard let link = try? slot.select("a.tb-embed-link").first(),
                  let videoURL = try? link.attr("href"),
                  let localVideo = videoFilesByURL[videoURL],
                  fileManager.fileExists(atPath: directory.appendingPathComponent(localVideo).path) else {
                _ = try? slot.removeClass("tb-video-slot")
                continue
            }

            keptFiles.insert(localVideo)
            let posterURL = (try? link.attr("title")) ?? ""
            var posterAttr = ""
            if !posterURL.isEmpty,
               let localPoster = posterFilesByURL[posterURL],
               fileManager.fileExists(atPath: directory.appendingPathComponent(localPoster).path) {
                keptFiles.insert(localPoster)
                posterAttr = " poster=\"\(localPoster)\""
            }
            let mime = videoMIMEType(for: localVideo)
            let playerHTML = """
            <figure class="tb-video">
              <video controls playsinline preload="metadata"\(posterAttr)>
                <source src="\(localVideo)" type="\(mime)" />
              </video>
            </figure>
            """
            _ = try? slot.after(playerHTML)
            try? slot.remove()
        }
        return keptFiles
    }

    /// Directly downloads and replaces `.tb-video-slot` elements during single-pass `localizeHTML`.
    func localizeVideoSlotsInPlace(
        in doc: Document,
        storyID: Int,
        settings: DownloadSettings
    ) async -> Int64 {
        guard settings.enableOfflineVideoDownloads,
              let slots = try? doc.select(".tb-video-slot").array(),
              !slots.isEmpty else { return 0 }

        var totalBytes: Int64 = 0
        for (index, slot) in slots.prefix(3).enumerated() {
            guard let link = try? slot.select("a.tb-embed-link").first(),
                  let rawHref = try? link.attr("href"),
                  let videoURL = URL(string: rawHref),
                  let asset = await downloadDirectVideo(
                      url: videoURL, storyID: storyID, stem: "vid_\(index)", settings: settings
                  ) else {
                _ = try? slot.removeClass("tb-video-slot")
                continue
            }

            totalBytes += asset.bytes
            var posterAttr = ""
            let rawPoster = (try? link.attr("title")) ?? ""
            if let posterURL = URL(string: rawPoster),
               !rawPoster.isEmpty,
               let poster = await downloadBestImage(
                   candidates: [posterURL], storyID: storyID, stem: "vid_poster_\(index)", settings: settings
               ) {
                totalBytes += poster.bytes
                posterAttr = " poster=\"\(poster.fileURL.lastPathComponent)\""
            }

            let mime = Self.videoMIMEType(for: asset.filename)
            let playerHTML = """
            <figure class="tb-video">
              <video controls playsinline preload="metadata"\(posterAttr)>
                <source src="\(asset.filename)" type="\(mime)" />
              </video>
            </figure>
            """
            _ = try? slot.after(playerHTML)
            try? slot.remove()
        }
        return totalBytes
    }
}
