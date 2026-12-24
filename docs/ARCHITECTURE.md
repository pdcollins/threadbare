# Threadbare Reader Architecture

Threadbare Reader is built with **Swift 6** (`SWIFT_STRICT_CONCURRENCY = complete`) and **SwiftUI**, split into five focused local Swift Packages plus the main iOS app and two app extensions.

## Module Dependency Graph

```mermaid
flowchart TD
    App["App (Threadbare)<br/>SwiftUI · iPhone & iPhone Duo · AppIntents · Live Activities · Spotlight"]
    ShareExt["ThreadbareShareExtension<br/>Save URL / HN thread to App Group queue"]
    WidgetExt["ThreadbareWidgetExtension<br/>Top Stories Widget · Flight Pack Live Activity"]

    HNCore["Packages/HNCore<br/>Models · Firebase & Algolia Clients · URLSanitizer"]
    OfflineStorage["Packages/OfflineStorage<br/>GRDB SQLite WAL · FTS5 · ArchiveFileStore · CloudKit Private Sync"]
    ArticleArchiver["Packages/ArticleArchiver<br/>Two-Phase Sync · Readability.js · SwiftSoup · Specialized Archivers · Apple Intelligence"]
    AudioReader["Packages/AudioReader<br/>Off-Main AVSpeechSynthesizer · Comment Formatter · Now Playing"]
    ExportKit["Packages/ExportKit<br/>EPUB 3 Generator · Markdown Highlights Exporter"]

    App --> HNCore
    App --> OfflineStorage
    App --> ArticleArchiver
    App --> AudioReader
    App --> ExportKit
    App --> ShareExt
    App --> WidgetExt

    ShareExt --> HNCore
    ShareExt --> OfflineStorage
    WidgetExt --> HNCore
    WidgetExt --> OfflineStorage

    OfflineStorage --> HNCore
    ArticleArchiver --> HNCore
    ArticleArchiver --> OfflineStorage
    AudioReader --> HNCore
    ExportKit --> HNCore
```

## Two-Phase Offline Flight Pack Pipeline

Bulk downloads separate network I/O from WebKit/Apple Intelligence formatting so background downloads complete reliably while the screen is locked and losing signal (e.g., boarding a flight or entering a tunnel) never strands downloaded posts:

```mermaid
sequenceDiagram
    participant UI as SwiftUI Feed / Live Activity
    participant Sync as OfflineSyncCoordinator
    participant Net as Firebase · Algolia · Publishers
    participant Disk as ArchiveFileStore (App Group)
    participant AI as Readability.js · SwiftSoup · Apple Intelligence
    participant DB as SQLite WAL + FTS5

    UI->>Sync: Trigger Flight Pack (N posts)
    rect rgba(255, 102, 0, 0.10)
        Note over Sync,Disk: Phase 1 — Network First (Foreground or Background via BGContinuedProcessingTask)
        Sync->>Net: Fetch raw HTML / PDF, full-res images, comments, companion links
        Net-->>Disk: Write raw_manifest.json + raw assets directly to disk
        Net-->>DB: Persist ranked comment trees & mark stagedPendingProcessing
    end
    rect rgba(0, 122, 255, 0.10)
        Note over Sync,DB: Phase 2 — 100% Offline Foreground Formatting (Auto-Resumes on Open)
        Sync->>Disk: Read raw_manifest.json + raw HTML/media
        Sync->>AI: Extract clean editorial DOM, prune promo junk, link local images
        AI-->>Disk: Write reader.html (and optional page.webarchive when online)
        Sync->>DB: Save ArchivedArticle metadata + FTS5 index + enforce LRU storage cap
    end
    Sync-->>UI: Update per-post badges, Live Activity & Widgets
```

If the user locks the screen or switches apps during Phase 1, `BGContinuedProcessingTask` finishes downloading all raw payloads to disk and marks them `stagedPendingProcessing`. Phase 2 pauses cleanly if the app moves to the background (never deleting staged downloads) and resumes automatically offline the instant Threadbare returns to the foreground.

## Module Responsibilities

- **`HNCore`**: Pure Swift `Sendable` models (`Story`, `Comment`, `ArchivedArticle`, `ReadingHighlight`, `FlightPackActivityAttributes`), `FirebaseHNClient`, `AlgoliaHNClient` (hybrid Algolia tree + Firebase `kids` ordering), and `URLSanitizer`. Zero UI or storage dependencies.
- **`OfflineStorage`**: `GRDB.swift` 7.x WAL-mode SQLite database with FTS5 full-text search across article text, story titles, and comment threads; `ArchiveFileStore` (`isExcludedFromBackup = true` + smart LRU eviction that protects bookmarked and in-flight items); JSON backup export/restore; and opt-in `PrivateCloudSyncManager` (CloudKit Private Database).
- **`ArticleArchiver`**: Two-phase `OfflineSyncCoordinator`, bundled `@mozilla/readability` bridge (`ReadabilityBridge`), `SwiftSoup` editorial sanitization, opt-in on-device `ArticleIntelligenceCleaner` (Apple Foundation Models), isolated `WKWebView.createWebArchiveData()` capture with `ContentBlockerRules`, native PDF passthrough, specialized archivers (GitHub READMEs, Claude/ChatGPT shared chats, X/Bluesky threads, YouTube metadata/summaries, HTML5 video), and 3-tier `BackgroundSyncManager` (`BGAppRefreshTask`, `BGProcessingTask`, iOS 26 `BGContinuedProcessingTask`).
- **`AudioReader`**: Off-main-thread `AVSpeechSynthesizer` engine (`SpeechAudioEngine`), `ArticleTextPreprocessor`, nested `CommentSpeechFormatter`, reorderable queue, saved playback positions, and Lock Screen / AirPods `MPNowPlayingInfoCenter` controls with artwork.
- **`ExportKit`**: On-device reflowable EPUB 3 generator (`EPUBBuilder`, powered by `ZIPFoundation`) for Apple Books and `MarkdownExporter` for highlights and notes.
- **`App` + `Extensions`**: Adaptive SwiftUI UI for standard iPhones (iOS 26/27 Liquid Glass bottom bar) and iPhone Duo (folded compact + unfolded two-column split with floating comment drawers), warm LRU `WKWebView` pool (`ReaderWebViewPool`), VoiceOver custom rotors, App Intents/Shortcuts, Live Activities, CoreSpotlight indexing, Share Extension, and WidgetKit.

## Storage Layout (App Group Container)

```text
group.<bundle-id>/
├── threadbare.sqlite           # GRDB WAL SQLite database (stories, comments, archives, highlights, FTS5)
└── OfflineArchive/             # isExcludedFromBackup = true
    └── <storyID>/
        ├── reader.html         # Sanitized Clean Reader body
        ├── reader_rendered.html# Theme-wrapped HTML loaded via loadFileURL
        ├── page.webarchive     # Optional isolated static Web fallback
        ├── article.pdf         # Native PDF passthrough (when applicable)
        └── hero.* / img_*.*    # Full-resolution local images & optional local videos
```
