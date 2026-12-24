<p align="center">
  <img src="docs/media/app-icon.svg" alt="Threadbare Reader App Icon" width="112" height="112" />
</p>

<h1 align="center">Threadbare Reader</h1>

<p align="center">
  <strong>A native, privacy-first, offline Hacker News reader for iOS and iPhone Duo.</strong>
</p>

<p align="center">
  <a href="https://github.com/pdcollins/threadbare/actions/workflows/ci.yml"><img src="https://github.com/pdcollins/threadbare/actions/workflows/ci.yml/badge.svg" alt="CI Status" /></a>
  <img src="https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white" alt="Swift 6.0" />
  <img src="https://img.shields.io/badge/iOS-26%2B-000000?logo=apple&logoColor=white" alt="iOS 26+" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MPL--2.0-orange.svg" alt="License: MPL-2.0" /></a>
  <a href="docs/PRIVACY_POLICY.md"><img src="https://img.shields.io/badge/Privacy-Data%20Not%20Collected-34C759" alt="Privacy: Data Not Collected" /></a>
</p>

Built with **Swift 6** and **SwiftUI** for reading Hacker News on flights, subways, and low-connectivity commutes — zero tracking, zero ads, no login required, and 100% open source under **MPL-2.0**.

---

## Highlights

- **Two-Phase Offline Flight Packs:** Concurrently downloads raw posts, full-resolution zoomable images, PDFs, comments (up to 10,000 per thread matching HN website ranking), and companion links first — including in the background while your screen is locked — then finishes Clean Reader & on-device Apple Intelligence formatting 100% offline whenever you open Threadbare, smoothly resuming if interrupted.
- **Clean Reader + Web Fallback:** Bundled `@mozilla/readability` + `SwiftSoup` editorial sanitization, custom typography & themes (including bundled SIL OFL **Atkinson Hyperlegible**, **OpenDyslexic**, and **Lexend** fonts), full-res tap-to-zoom lightbox, isolated offline `.webarchive` Web fallback, native `PDFKit` support with `#page=N` jumping, and opt-in local HTML5 `<video>` caching.
- **First-Class Specialized Archivers:** Native offline support for **GitHub READMEs**, **Claude & ChatGPT shared chats**, **X / Bluesky threads**, and **YouTube video metadata & summaries**.
- **Opt-In On-Device Apple Intelligence:** Uses Apple Foundation Models 100% locally (zero cloud calls) to prune promo junk blocks, normalize broken headers, and filter non-editorial images without ever rewriting article prose.
- **Offline Audio Reader:** On-device `AVSpeechSynthesizer` narration for both posts and nested comment chains, with Lock Screen artwork/controls, interactive scrubbing, auto-scrolling follow-along transcript, reorderable queue, and persisted active playback + queue.
- **Adaptive Native Layouts:**
  - **iPhone Duo:** Trailing vertical toolbar, folded compact view, and unfolded two-column split view with smooth floating left/right/bottom comment drawers.
  - **Standard iPhones:** Apple-native iOS 26/27 Liquid Glass bottom bar for Search, Audio, Downloads, Comments, Share, and Reader/Web switching.
- **Full iOS Ecosystem:** Background downloads (`BGAppRefreshTask`, `BGProcessingTask`, `BGContinuedProcessingTask`), Live Activities & Dynamic Island, Home/Lock Screen Widgets, Share Extension, CoreSpotlight indexing, EPUB 3 export to Apple Books, Markdown highlights export, and opt-in Private iCloud Sync for bookmarks, read state, highlights, muted domains, and reading/audio preferences.

---

## Requirements

- **macOS** with **Xcode 27.3+** (iOS 26.0 deployment target; Xcode 26.6+ builds for standard iOS 26, while **Xcode 27.3+** enables iPhone Duo `verticalBarEdge` detection and iOS 27 multimodal Apple Intelligence image filtering)
- **XcodeGen** & **SwiftLint** (`brew install xcodegen swiftlint`)

## Build From Source

```bash
# 1. Clone the repository
git clone https://github.com/pdcollins/threadbare.git
cd threadbare

# 2. Create your local signing configuration (gitignored — never committed)
cp Config/Local.xcconfig.template Config/Local.xcconfig
# Edit Config/Local.xcconfig with your Apple Developer Team ID and Bundle ID

# 3. Generate the Xcode project and open it
xcodegen generate
open Threadbare.xcodeproj
```

### Running Lint & Tests

```bash
# Strict SwiftLint verification
swiftlint lint --strict

# Run all 5 local Swift package test suites on an available iOS Simulator
SIM_ID=$(xcrun simctl list devices available iPhone | grep -Eo '[A-F0-9-]{36}' | head -n 1)
for pkg in HNCore OfflineStorage ExportKit AudioReader ArticleArchiver; do
  (cd "Packages/$pkg" && xcodebuild test -scheme "$pkg" -destination "id=$SIM_ID")
done
```

---

## Architecture

- **`App/`** — SwiftUI views, adaptive iPhone Duo & standard iPhone navigation, Reader theming/CSS, Live Activities, Spotlight, and App Intents.
- **`Extensions/`** — `ThreadbareShareExtension` (Save URL / HN thread to offline queue) and `ThreadbareWidgetExtension` (Home/Lock Screen widgets + Live Activity UI).
- **`Packages/HNCore`** — Firebase HN API & Algolia HN Search clients, HN comment ranking alignment, URL tracker sanitizer, and models.
- **`Packages/OfflineStorage`** — GRDB SQLite WAL database, FTS5 full-text search, LRU storage eviction, JSON backups, and opt-in CloudKit Private Sync.
- **`Packages/ArticleArchiver`** — Two-phase offline sync coordinator, bundled `Readability.js` bridge, HTML sanitizer, Apple Intelligence cleaner, and specialized archivers (GitHub, Claude/ChatGPT, X/Bluesky, YouTube, HTML5 video, PDF).
- **`Packages/AudioReader`** — Off-main-thread `AVSpeechSynthesizer` engine, comment-chain speech formatter, queue management, and Lock Screen Now Playing integration.
- **`Packages/ExportKit`** — Offline EPUB 3 generator (for Apple Books) and Markdown highlight/note exporter.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), [CHANGELOG.md](CHANGELOG.md), and [docs/PRIVACY_POLICY.md](docs/PRIVACY_POLICY.md) for more details.

---

## Privacy & Security

Threadbare Reader collects **zero user data** (`Data Not Collected` on the App Store). No analytics, no ads, no third-party tracking SDKs, and no developer servers.

- Read our [Privacy Policy](docs/PRIVACY_POLICY.md).
- To privately report HTML sanitization, parser, or security issues, see [SECURITY.md](SECURITY.md).

## Contributing

Contributions are welcome! See [CONTRIBUTING.md](CONTRIBUTING.md) and our [Code of Conduct](CODE_OF_CONDUCT.md).

## License & Third-Party Notices

Licensed under the **Mozilla Public License Version 2.0 (MPL-2.0)** — see [LICENSE](LICENSE).
Third-party open-source attributions are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
