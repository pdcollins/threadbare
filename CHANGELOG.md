# Changelog

All notable changes to **Threadbare Reader** will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Planned UX polish and community feedback updates.

## [1.0.0] - 2026-12-24

### Added
- **Two-Phase Offline Flight Packs:** Concurrent raw download of Top, Best, New, Ask, Show, and Jobs posts, full-resolution images, PDFs, comment trees (up to 10,000 comments matching HN ranking), and companion links (continuing in the background while locked via `BGContinuedProcessingTask`), followed by 100% offline Reader & Apple Intelligence formatting whenever the app is open.
- **Clean Reader & Offline Web Fallback:** Bundled `@mozilla/readability` + `SwiftSoup` editorial sanitization, bundled SIL OFL accessibility fonts (`Atkinson Hyperlegible`, `OpenDyslexic`, `Lexend`), tap-to-zoom full-resolution image lightbox, isolated static `.webarchive` fallback, native `PDFKit` viewer with `#page=N` links, and opt-in local HTML5 `<video>` caching.
- **Specialized Archivers:** Native offline formatting for GitHub READMEs, Claude & ChatGPT shared chats, X & Bluesky threads, and YouTube metadata/summaries.
- **Opt-In On-Device Apple Intelligence:** 100% local Foundation Models junk-block pruning, header normalization, and iOS 27 multimodal promo image filtering.
- **Offline Audio Reader:** Off-main-thread `AVSpeechSynthesizer` narration for articles and nested comment chains with Lock Screen controls, artwork, speed presets, scrubbing, and reorderable queue.
- **Adaptive iOS & iPhone Duo UI:** Native iOS 26/27 Liquid Glass navigation for standard iPhones plus folded/unfolded two-column layouts and floating comment drawers for iPhone Duo.
- **iOS Ecosystem & Privacy:** Background prefetch (`BGAppRefreshTask`, `BGProcessingTask`, `BGContinuedProcessingTask`), Live Activities & Dynamic Island, Home/Lock Screen Widgets, Share Extension, CoreSpotlight indexing, App Intents/Shortcuts, EPUB 3 export, Markdown highlights export, and opt-in CloudKit Private Sync with zero tracking (`Data Not Collected`).

[Unreleased]: https://github.com/pdcollins/threadbare/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/pdcollins/threadbare/releases/tag/v1.0.0
