# Threadbare Architecture Overview

## Module Graph
- **`HNCore`**: Pure Swift `Sendable` models, `FirebaseHNClient`, `AlgoliaHNClient`, and `URLSanitizer`. Zero UI or storage dependencies.
- **`OfflineStorage`**: `GRDB.swift` 7.x WAL-mode SQLite + FTS5 full-text search (`DatabaseManager`, `StoryRepository`), `ArchiveFileStore` (`isExcludedFromBackup = true` + LRU eviction), and opt-in `PrivateCloudSyncManager` (CloudKit Private Database).
- **`ArticleArchiver`**: Dual-mode offline extractor (`SwiftSoup` + `ReadabilityBridge` + `WKWebView.createWebArchiveData()` + `ContentBlockerRules`), native PDF passthrough, `OfflineSyncCoordinator`, and 3-tier `BackgroundSyncManager` (`BGAppRefreshTask`, `BGProcessingTask`, iOS 26 `BGContinuedProcessingTask`).
- **`ExportKit`**: On-device reflowable EPUB 3 generator (`EPUBBuilder`) for Apple Books + `MarkdownExporter`.
- **`AudioReader`**: 100% on-device `AVSpeechSynthesizer` narration controller with code-block preprocessing, background audio session, and Lock Screen/AirPods `MPNowPlayingInfoCenter` controls.
- **`App` + `Extensions`**: SwiftUI adaptive iPhone & iPhone Duo UI, VoiceOver custom rotors, App Intents, Live Activities, CoreSpotlight, Safari Share Extension, and WidgetKit.
