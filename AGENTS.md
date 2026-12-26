# AGENTS.md — Threadbare Reader

Instructions for coding agents working in this repository.

## Project Overview

Threadbare Reader is a native, privacy-first, offline Hacker News reader for iOS 26+/27+ and iPhone Duo, built with **Swift 6** (`SWIFT_STRICT_CONCURRENCY = complete`) and **SwiftUI**.

- **`App/`** — SwiftUI views, adaptive standard iPhone & iPhone Duo navigation, Reader CSS/theming, Live Activities, Spotlight, and App Intents.
- **`Extensions/`** — `ThreadbareShareExtension` and `ThreadbareWidgetExtension`.
- **`Packages/HNCore`** — Sendable models, Firebase & Algolia HN clients, comment ranking, and `URLSanitizer`.
- **`Packages/OfflineStorage`** — GRDB SQLite WAL + FTS5 storage, `ArchiveFileStore`, backups, and opt-in CloudKit Private Sync.
- **`Packages/ArticleArchiver`** — Two-phase offline sync coordinator, bundled `Readability.js` bridge, `SwiftSoup` sanitizer, specialized archivers, and opt-in on-device Apple Intelligence cleaner.
- **`Packages/AudioReader`** — Off-main-thread `AVSpeechSynthesizer` engine, comment speech formatter, queue, and Now Playing integration.
- **`Packages/ExportKit`** — Offline EPUB 3 generator and Markdown highlights exporter.

See `docs/ARCHITECTURE.md` for detailed data flow and storage layout.

## Xcode Project & Configuration Rules

- **`Threadbare.xcodeproj` is generated and gitignored.** Never hand-edit `.xcodeproj` files. Make target, build setting, scheme, or package changes in `project.yml`, then regenerate:
  ```bash
  xcodegen generate
  xcode-build-server config -project Threadbare.xcodeproj -scheme Threadbare
  ```
- **Re-run `xcodegen generate`** whenever you add, rename, or delete Swift files, resource directories, or targets.
- **`Config/Local.xcconfig` is local and gitignored** (copied from `Config/Local.xcconfig.template`). Never commit `Config/Local.xcconfig`, signing certificates, or personal bundle IDs.
- **Identifier alignment:** Runtime code derives App Group (`group.<bundleID>`) and CloudKit (`iCloud.<bundleID>`) identifiers from `Bundle.main.bundleIdentifier`. Keep `APP_GROUP_IDENTIFIER` and `ICLOUD_CONTAINER_IDENTIFIER` aligned with `PRODUCT_BUNDLE_IDENTIFIER`.

## Build, Lint & Test Verification (CI Parity Required)

**All changes must pass the same checks as GitHub CI (`.github/workflows/ci.yml`) before finishing or submitting a PR:**
1. **Strict SwiftLint** (`swiftlint lint --strict`) with **0 violations**.
2. **Clean XcodeGen project generation** (`xcodegen generate`) whenever `project.yml`, targets, resources, or Swift files change.
3. **Full iOS Simulator build** of the `Threadbare` scheme (`Threadbare`, `ThreadbareShareExtension`, `ThreadbareWidgetExtension`) with `CODE_SIGNING_ALLOWED=NO` (ensuring builds succeed without personal signing assets).
4. **All five Swift package test suites passing** (`HNCore`, `OfflineStorage`, `ExportKit`, `AudioReader`, `ArticleArchiver`) on an available iOS Simulator.

If you add a new local Swift package, target, or test bundle for standard CI checks, wire it into both `Threadbare.xctestplan` and `.github/workflows/ci.yml` so local and CI checks stay in sync. (On-demand UI/QA tests live separately in `ThreadbareQA.xctestplan` — see **On-Demand Full QA Process** below.)

## On-Demand Full QA Process (Do Not Run on Every Change)

Threadbare includes a full-stack Simulator & UI QA workflow covering Standard iPhone (`iPhone 18 Pro`) and foldable iPhone Duo (`iPhone Duo` — folded `hinge 0` and unfolded `hinge 180`), animations, visual layout, accessibility, widgets/Live Activities, console hygiene, and live-HN smoke testing:

- **Master Checklist:** `docs/QA_CHECKLIST.md` (`QA-01` through `QA-15`)
- **Agent Execution Skill:** `.agents/skills/threadbare-qa/SKILL.md`
- **DEBUG QA Harness:** `App/Sources/QA/` (`--qa-reset`, `--qa-seed-fixtures`, `--qa-offline`, `--qa-flight-pack-banner`, `--qa-open-url`, `--qa-seed-share-queue`)
- **On-Demand UI & Hitch Test Plan:** `ThreadbareQA.xctestplan` (`ThreadbareUITests`, including `XCTMetric` scroll & cold-launch benchmarks)

**Important:** Treat this entire QA stack as **on-demand only**. Do **not** run `ThreadbareQA.xctestplan` or interactive Simulator QA passes on routine edits unless the user explicitly asks for QA testing (e.g., "run full QA", "run Duo QA", or "run QA-08"). When requested, follow `.agents/skills/threadbare-qa/SKILL.md` and deliver a structured QA report artifact.

```bash
# On-demand UI & performance QA test plan (only when requested)
SIM_ID=$(xcrun simctl list devices available iPhone | grep -Eo '[A-F0-9-]{36}' | head -n 1)
set -o pipefail
xcodebuild test \
  -project Threadbare.xcodeproj \
  -scheme Threadbare \
  -testPlan ThreadbareQA \
  -destination "id=$SIM_ID" \
  CODE_SIGNING_ALLOWED=NO | xcbeautify
```

When Xcode is open and the `xcode` MCP server (`xcrun mcpbridge`) is connected, prefer its tools for incremental builds, diagnostics, previews, and tests. Otherwise (or for full CLI verification), run:

### 1. Strict Lint (0 violations required)
```bash
swiftlint lint --strict
```
Note `.swiftlint.yml` enables `empty_count`, `explicit_init`, `fatal_error_message`, and `sorted_imports` (keep `import` lines alphabetically sorted).

### 2. Build + Full Unified Test Suite (`Threadbare.xctestplan`)
All five local Swift package test suites are wired into the `Threadbare` scheme via `Threadbare.xctestplan`:
```bash
SIM_ID=$(xcrun simctl list devices available iPhone | grep -Eo '[A-F0-9-]{36}' | head -n 1)
set -o pipefail
xcodebuild test \
  -project Threadbare.xcodeproj \
  -scheme Threadbare \
  -destination "id=$SIM_ID" \
  CODE_SIGNING_ALLOWED=NO | xcbeautify
```

### 3. Targeted Single-Package Tests (Fast Iteration)
Pass `-only-testing:<TestBundle>` (valid bundles: `HNCoreTests`, `OfflineStorageTests`, `ExportKitTests`, `AudioReaderTests`, `ArticleArchiverTests`):
```bash
xcodebuild test \
  -project Threadbare.xcodeproj \
  -scheme Threadbare \
  -destination "id=$SIM_ID" \
  -only-testing:HNCoreTests \
  CODE_SIGNING_ALLOWED=NO | xcbeautify
```

### 4. Build-Only Verification (No Simulator Boot)
```bash
xcodebuild build \
  -project Threadbare.xcodeproj \
  -scheme Threadbare \
  -destination 'generic/platform=iOS Simulator' \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=YES \
  CODE_SIGNING_ALLOWED=NO | xcbeautify
```

## Engineering Guardrails

- **Privacy-First ("Data Not Collected"):** Never introduce third-party analytics, ads, telemetry, or tracking SDKs.
- **Standard iPhone + iPhone Duo Layouts:** Any change to navigation, toolbars, sheets, or split views must preserve both standard iPhone (`isStandardCompactPhone`, test on e.g. `iPhone 18 Pro` simulator) and iPhone Duo (`!isStandardCompactPhone`, test on `iPhone Duo` simulator — folded compact and unfolded two-column split).
- **Swift 6 Strict Concurrency:** Keep `SWIFT_STRICT_CONCURRENCY = complete` warning-free (`Sendable`, proper actor isolation, `@MainActor` UI state).
- **Two-Phase Offline Sync Invariant:** Keep Phase 1 (network download + raw disk persistence) decoupled from Phase 2 (100% offline Readability/sanitization/Apple Intelligence formatting) so background interruption never discards staged downloads.
- **Testing Conventions:** Write new unit tests with Swift Testing (`import Testing`, `@Test`, `#expect`). Keep suites that share `WKWebView`/`ReadabilityBridge` or stateful audio controllers marked `@Suite(.serialized)` to avoid race conditions.
