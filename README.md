# OfflineHN (Working Title) — Privacy-First Offline Hacker News Reader for iOS & iPhone Duo

A native **Swift 6.4 / SwiftUI** Hacker News reader built for offline reading on flights, subways, and low-connectivity commutes—with zero tracking, zero ads, no login required, and first-class **iPhone Duo** support.

## Highlights
- **Pure Reader (No Login):** 100% API-driven via official Firebase HN API + Algolia HN Search API. Includes a 1-tap *Open in Safari to Vote / Reply* escape hatch.
- **Full-Page Offline Archiving:** Reader Mode (bundled `@mozilla/readability` + `SwiftSoup` local image caching), full-fidelity `WKWebView` `.webarchive` fallback, native `PDFKit` caching, and SQLite **FTS5** full-text search across articles and comments.
- **Configurable Background Prefetch:** `BGAppRefreshTask`, `BGProcessingTask` (Wi-Fi/charging/Low Power Mode aware), `BGContinuedProcessingTask` ("Download Flight Pack"), plus an Apple Shortcuts App Intent for exact-time automations.
- **iPhone Duo Native:** Book-pose `ArrangementView(.split)` showing Article (left) + HN Comments (right) aligned to the hinge, `ReservedRegion` awareness, and trailing vertical toolbar `visibilityPriority`.
- **Ecosystem & Accessibility:** VoiceOver custom `"Top-Level Comments"` rotor, Dynamic Type (`AX5`), on-device `AVSpeechSynthesizer` audio reader with Lock Screen controls, EPUB 3 export to Apple Books, Live Activities, CoreSpotlight, Share Extension, Widgets, and opt-in CloudKit Private DB sync (preserving the App Store *"Data Not Collected"* label).

## Quick Setup on M1 MacBook Pro (Xcode 27.3+)
1. Install [Xcode 27.3+](https://developer.apple.com/news/releases/) (macOS Tahoe 26.6+ / macOS 27.x) and the iOS 27.3 Simulator Runtime.
2. Install XcodeGen and linters:
   ```bash
   brew install xcodegen swiftlint swiftformat
   ```
3. Copy the local signing template and fill in your Apple Developer Team ID and chosen Bundle ID:
   ```bash
   cp Config/Local.xcconfig.template Config/Local.xcconfig
   ```
4. Download `@mozilla/readability`'s `Readability.js` into `Packages/ArticleArchiver/Sources/ArticleArchiver/Resources/Readability.js` (so zero external JS CDNs are ever contacted).
5. Generate the Xcode project and open it:
   ```bash
   xcodegen generate
   open OfflineHN.xcodeproj
   ```
6. Push this pre-initialized Git repository to GitHub when ready:
   ```bash
   git remote add origin https://github.com/<your-username>/<your-repo>.git
   git push -u origin main
   ```
