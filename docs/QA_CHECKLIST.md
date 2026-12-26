# Threadbare Reader — Master QA Checklist

Comprehensive, ID-indexed quality assurance specification for Threadbare Reader across **Standard iPhone** (`iPhone 18 Pro`) and **iPhone Duo** (`iPhone Duo` — folded compact & unfolded two-column split).

> **Execution Model:** This QA suite is **on-demand** (not executed on every code change). Agents run it when explicitly requested using the workspace skill at `.agents/skills/threadbare-qa/SKILL.md`.

---

## Device & Posture Matrix

Every full QA run must validate all five device postures:

| Matrix ID | Simulator | Posture / Configuration | Expected Layout Mode |
|---|---|---|---|
| **D1** | `iPhone 18 Pro` | Portrait | `isStandardCompactPhone == true` · `NavigationStack` · top feed menu + bottom Liquid Glass bar |
| **D2** | `iPhone 18 Pro` | Landscape (`landscapeLeft`) | `isStandardCompactPhone == true` · compact `NavigationStack` · portrait-style bottom comment drawer |
| **D3** | `iPhone Duo` | Folded (`hinge 0`, Portrait) | `isStandardCompactPhone == false` · `NavigationStack` · `FeedTitleMenuButton` + divider + filter capsule · iOS 27 side-rail toolbar |
| **D4** | `iPhone Duo` | Unfolded (`hinge 180`, Portrait) | `isStandardCompactPhone == false` · 2-column `NavigationSplitView` · portrait comment drawer |
| **D5** | `iPhone Duo` | Unfolded (`hinge 180`, Landscape) | `isStandardCompactPhone == false` · 2-column `NavigationSplitView` · `isLandscapeWide == true` · floating left/right comment drawer |

---

## Launch Arguments (DEBUG QA Harness)

Pass via `DeviceInteractionInstallAndRun` (`commandLineArguments`) or `XCUIApplication.launchArguments`:

| Flag | Effect |
|---|---|
| `--qa-reset` | Clears App Group SQLite database, `OfflineArchive/`, and QA-relevant `UserDefaults` keys before startup. |
| `--qa-seed-fixtures` | Synchronously seeds deterministic stories (`900101`–`900125`), comments, local PNG images, multi-page PDF, `.html` web fallbacks, highlights, and feed caches, and suppresses automatic live HN overwrites. |
| `--qa-offline` | Forces `AppContainer.isOnline = false` regardless of Simulator host networking. |
| `--qa-flight-pack-banner` | Displays an active `FlightPackProgressBannerView` and `StoryStageAnimator` progress state for overlay/animation/triple-overlap checks. |
| `--qa-open-url <url>` | Triggers the app's deep-link handler on launch (e.g. `threadbare://story/900101`). |
| `--qa-seed-share-queue` | Inserts a queued URL into `shared_queue` to verify foreground Share Extension queue draining. |

---

## Severity & Outcome Rubric

- **PASS**: Matches expected behavior with zero visual, layout, functional, or console regressions.
- **FAIL (P0 — Crash / Blocker)**: Crash, hang, unexpected PID exit, blank screen, data loss, or broken primary navigation.
- **FAIL (P1 — Functional Bug)**: Control unresponsive, wrong navigation target, state fails to persist, incorrect data displayed.
- **FAIL (P2 — Visual / Layout / Animation Oddity)**: Overlapping text, truncated labels, clipped buttons, Liquid Glass toolbar detachment on Duo, white flash on reader load, broken safe-area clearance above mini-player, janky/broken transition.
- **FAIL (P3 — Accessibility / Polish)**: Missing or misleading `accessibilityLabel`, contrast issue, Dynamic Type `AX3` overflow, non-fatal console warning/constraint break.
- **SIM-LIMITED**: Verified as far as iOS Simulator permits; hardware spot-check required (listed explicitly in each section).

---

## QA-01: App Launch, Lifecycle & Deep Links

- [ ] **QA-01.1 Cold Launch**: Launch with `--qa-reset --qa-seed-fixtures` on `D1` and `D3`. First meaningful feed frame renders promptly without launch hang, crash, or blank screen.
- [ ] **QA-01.2 Deep Link Opening**: Launch with `--qa-reset --qa-seed-fixtures --qa-open-url threadbare://story/900101`. App opens directly to Story `900101` (`NavigationStack` push on compact; detail pane on unfolded Duo).
- [ ] **QA-01.3 Background & Foreground Resume**: Press Home (`b h`), pause briefly, reactivate app. UI state, selected story, scroll state, and audio player state remain intact with zero crashes.
- [ ] **QA-01.4 Share Extension Queue Drain**: Launch with `--qa-reset --qa-seed-fixtures --qa-seed-share-queue --qa-offline` (verifying HN link preserved while offline) and online (verifying external queued link is saved/bookmarked into library).

## QA-02: Adaptive Layout & iPhone Duo Continuity

- [ ] **QA-02.1 Standard iPhone Chrome (`D1`)**: Top bar shows feed menu (`Top ⌄`) on leading and Settings gear on trailing; bottom bar shows Liquid Glass Search + Audio button + Bulk Download button.
- [ ] **QA-02.2 Standard iPhone Article Bar (`D1`)**: Article bottom toolbar displays `Comments · Listen · Share · More` evenly spaced; top bar shows `Reader | Web` segmented picker when applicable.
- [ ] **QA-02.3 Duo Folded Chrome (`D3`, `hinge 0`)**: `StoryFeedHeaderBar` shows compact feed label + vertical divider + `All / Offline / Bookmarked` capsule; `Settings`, `Audio`, and `Bulk Download` stay anchored in the iOS 27 side-rail pill.
- [ ] **QA-02.4 Duo Side-Rail Anchor Invariant (`D3`/`D4`/`D5`)**: Trigger bulk download / `--qa-flight-pack-banner` and confirm `BulkDownloadToolbarButton` **never detaches** from the side-rail pill across idle, checking, downloading, processing, and up-to-date states.
- [ ] **QA-02.5 Duo Unfolded Split View (`D4`/`D5`, `hinge 180`)**: Left sidebar shows feed title + filter capsule; right detail shows `"Select a Post"` placeholder before selection and selected-row highlight fill once a story is selected.
- [ ] **QA-02.6 Live Fold ↔ Unfold Continuity**: Open Story `900101` on `iPhone Duo` (`hinge 0`), scroll partway down, open Comments, then unfold (`hinge 180`) and rotate to landscape (`D5`), then fold back (`hinge 0`). Verify:
  - Active story stays selected (no return to empty placeholder).
  - Reader stays painted (no blank white flash).
  - Comments drawer adapts smoothly between bottom sheet and floating side panel.
- [ ] **QA-02.7 Orientation Continuity (`D1` ↔ `D2`, `D4` ↔ `D5`)**: Rotate device while on Feed, Article Reader, Comments Drawer, Image Lightbox, and Settings. Verify zero clipped headers or stuck overlays.

## QA-03: Story Feeds, Filtering, Search & Multi-Select

- [ ] **QA-03.1 Feed Switching**: Switch between `Top`, `Best`, `New`, `Ask`, `Show`, `Jobs`. List updates cleanly and scrolls to top.
- [ ] **QA-03.2 Filter Capsule & Re-Tap Scroll-to-Top**: Switch `All` → `Offline` → `Bookmarked` → `All`. Verify spring capsule animation, correct row filtering, and that tapping the active segment while scrolled down scrolls smoothly back to top.
- [ ] **QA-03.3 Search & Empty States**:
  - Search `"SQLite"` (matches seeded fixture `900101` via FTS5) → shows matching stories.
  - Search `"zzzz-no-match-999"` → shows `"No Results"` + `"Clear Search"` button; tapping Clear Search restores feed.
  - Clear bookmarks or filter with zero matches → verify `"No Bookmarked Posts"` / `"No Offline Posts Yet"` / `"All Caught Up"` empty states render cleanly with working action buttons.
- [ ] **QA-03.4 Row Swipe Actions**:
  - Leading swipe → Bookmark / Unsave (orange bookmark badge toggles on row).
  - Trailing swipe → Read / Unread (title opacity dims/brightens) and Queue Audio (adds to audio queue).
- [ ] **QA-03.5 Row Context Menu**: Long-press a story row → verify `Download/Re-download Offline`, `Bookmark`, `Listen` submenu (`Listen Now`, `Add to Queue`), `Share Link`, `Copy Link`, `Open Link in Browser`, `Open Hacker News in Browser`, and `Mute <domain>`.
- [ ] **QA-03.6 Domain Muting**: Mute `mutable-domain.test` via context menu → rows from that domain disappear immediately and appear under Settings → Muted Domains.
- [ ] **QA-03.7 Multi-Select Mode (`D1` and `D3`/`D4`)**: Activate 2-finger pan gesture (`mt`) on list rows:
  - Standard iPhone (`D1`): Top bar shows `"N Selected"` + `"Done"`; bottom bar switches to `Mark Read`, `Mark Unread`, `Download Selected`, `Delete Local Copies` with accurate enable/disable states.
  - iPhone Duo (`D3`/`D4`): Floating Liquid Glass `FeedMultiSelectActionBar` capsule appears docked at bottom (clears audio mini-player if visible).
  - Verify batch Mark Read, batch Mark Unread, and batch Delete Local Copies confirmation alert (`Delete Local Copies` vs. `Cancel`).

## QA-04: Two-Phase Offline Sync & Flight Pack UI

- [ ] **QA-04.1 Per-Story Sync Badges**: Verify every badge archetype renders cleanly in the 30×30pt slot without clipping:
  - `readerCached` / `webArchiveCached`: green `checkmark.circle.fill` (`900101`)
  - `pdfCached`: green `doc.fill` (`900102`)
  - `commentsOnlyPaywalled` (paywall/error): yellow `exclamationmark.circle` (`900105`)
  - `commentsOnlyPaywalled` (unsupported social): secondary `hand.raised.slash` (`900106`)
  - `webArchiveOnly`: yellow `exclamationmark.circle` (`900108`)
  - `stagedPendingProcessing`: blue breathing processing icon (`900109`)
  - `notDownloaded`: orange `arrow.down.circle` (`900110`)
- [ ] **QA-04.2 Flight Pack Banner & Bulk Menu**: Long-press bulk download button → menu offers `Download 10/20/30/50 Posts`. With `--qa-flight-pack-banner`, verify `FlightPackProgressBannerView` displays phase label, `completed/total`, story title, progress bar, and working Cancel (`xmark.circle.fill`) button.
- [ ] **QA-04.3 Up-to-Date Feedback Cycle**: Trigger bulk download when all target posts are already cached → button transitions through checking → green checkmark → returns to idle download icon.

## QA-05: Article Reader — Content Archetypes & Modes

- [ ] **QA-05.1 Clean Reader HTML (`900101`)**: Renders masthead eyebrow, serif title, deck excerpt, meta row (`byline · N min read · ▲ score`), body prose, code block, and local inline images. Scrolling shows 2.5pt orange `ReaderTopProgressOverlay` bar at top; leaving and re-opening restores scroll position.
- [ ] **QA-05.2 Reader ↔ Web Mode Switch (`900101`)**: Toggle segmented control `Reader` → `Web` → `Reader`. Verify offline `web_fallback.html` renders without error, and returning to `Reader` stays crisp with no blank screen.
- [ ] **QA-05.3 Native PDF Reader (`900102`)**: Mode picker hides for PDFs; `PDFKitView` renders multi-page document continuously; scrolling updates persisted page; Find-in-Page highlights matches inside PDF.
- [ ] **QA-05.4 Self-Text & Embedded Links (`900103`)**: Ask/Show HN post renders sanitized self-text HTML plus horizontal `EmbeddedLinksStripView`. Tapping an embedded link card opens `LinkedArticleReaderSheet`, displaying clean cached article, `Save Offline` toast, `Bookmark` toast, `Open in Browser`, and `Done` dismissal.
- [ ] **QA-05.5 Discussion-Only Post (`900104`)**: Renders `ArticleDiscussionOnlyPostView` with `"Read N Comments"` button; tapping it opens the comments drawer.
- [ ] **QA-05.6 Paywall & Fallback Views (`900105`, `900106`, `900107`, `900108`)**:
  - `900105`: `ArticlePaywallBanner` + `ArticleOfflineFallbackView` (`Retry Download`, `Open in Browser`).
  - `900106`: `ArticleUnsupportedSourceView` (`"Instagram Isn't Supported Offline"` + `"View in Browser"` + `"Read Comments"`).
  - `900107`: Oversized PDF view (`"PDF Exceeds Size Limit"` + `"Settings"` button opens `SettingsView` + `"Retry Download"`).
  - `900108`: Partial web-only fallback shows `"Open Offline Web View"` primary CTA which switches to `.webArchive` mode cleanly.

## QA-06: Full-Screen Image Lightbox

- [ ] **QA-06.1 Open & Chrome Toggle**: Tap inline image inside `900101` → `ImageLightboxView` opens full-screen with dimensions pill, caption bar, Close (`xmark`), and Share button. Single-tap toggles chrome visibility smoothly.
- [ ] **QA-06.2 Zoom & Dismiss Gestures**: Double-tap zooms in (`2.6×`) and double-tap again resets (`1.0×`). Two-finger pinch (`mt`) zooms smoothly. While unzoomed, drag down (>120pt) dismisses lightbox; while zoomed, vertical drag pans instead of dismissing.

## QA-07: Typography, Themes, Find-in-Page, Highlights & Export

- [ ] **QA-07.1 ReaderThemeSheet (`Reader` mode)**: Open Typography & Theme from article menu. Test all 5 themes (`System`, `Light`, `Sepia`, `Dark`, `True Black (OLED)`), all 6 fonts (including bundled `Atkinson Hyperlegible`, `OpenDyslexic`, `Lexend`), Font Size stepper (`13–30pt`), Line Height stepper (`1.2–2.2×`), Letter Spacing stepper (`0.0–2.0pt`). Verify live preview AND live CSS update in underlying WebView **without resetting scroll position**.
- [ ] **QA-07.2 Find in Page**: Open Find in Page from article menu → type `"architecture"` in `900101` → verify `current/total` counter, Next (`chevron.down`) / Previous (`chevron.up`) stepping, and `Done` clears highlights and hides bar. Repeat inside PDF `900102`.
- [ ] **QA-07.3 Highlights CRUD & Jump**:
  - Create highlight via article menu `Highlight` → `HighlightComposerSheet` (verify `Save` disabled when quote empty; enter quote + note → `Save`).
  - Verify `<mark class="tb-highlight">` appears inline in Reader.
  - Open `All Highlights & Notes` (`HighlightsListView`): verify pre-seeded & newly created highlights appear, filter search works, context menu (`Open Post at Highlight`, `Copy Quote`, `Copy Quote & Note`, `Share Highlight`, `Delete Highlight`) works, tapping a highlight dismisses sheet and jumps to quote in Reader.
  - Verify swipe-to-delete and 2-finger multi-select batch delete confirmation alert.
- [ ] **QA-07.4 Share & Export Menu**: Open Share menu → verify `Share Post Link`, `Share Hacker News Link`, `Export as Book` (generates EPUB 3 or PDF and opens `UIActivityViewController`), and `Export as Markdown` (opens share sheet with Markdown content).

## QA-08: Comments Drawer & Discussion Tree

- [ ] **QA-08.1 Portrait Drawer Gestures (`D1`/`D3`/`D4`)**: Open comments via toolbar button or row comment count badge → drawer slides up to 72% height with dimmed backdrop. Drag header up → expands to 90%. Drag down or tap backdrop / close button → dismisses smoothly.
- [ ] **QA-08.2 Landscape Wide Drawer (`D5`, Duo Unfolded Landscape)**: Open comments → floating rounded panel appears on trailing side with 72pt clearance from side rail. Tap Swap Side button (`sidebar.left` / `sidebar.right`) → smoothly animates to leading side and back. Swipe header toward edge → dismisses. Long-press Comments toolbar button → context menu offers `Open Comments on Left` / `Open Comments on Right`.
- [ ] **QA-08.3 Comment Tree Operations (`900101`)**:
  - Verify colored depth bars (`depth 1+`), orange `OP` badge, and dimmed deleted comment styling.
  - Tap a parent comment → collapses descendants and shows `+N` badge; close & reopen story → collapsed state persists from SQLite.
  - Tap Collapse All / Expand All header button → toggles all top-level threads.
  - Type query in `Filter N comments` → matching comments stay full opacity while ancestor context rows dim (`0.62`); tap clear button (`xmark.circle.fill`) to reset.
  - Tap floating `Next top-level comment` (`chevron.down`) and `Scroll comments to top` (`arrow.up`).
  - Tap an internal HN link inside a comment → navigates in-app to target story (`900103`).
  - Tap an external HTTP link inside a comment → opens `LinkedArticleReaderSheet` (when `Open In-App Links in Reader` is ON).
  - Long-press comment → verify `Copy Comment`, `Save as Highlight`, `Listen from Here`, `Share Comment Link`, `Open Comment on HN`.

## QA-09: Audio Reader & Mini-Player

- [ ] **QA-09.1 Playback Launch & Layout Clearance (`D1`, `D3`, `D4`, `D5`)**: Trigger `Listen → Listen Now` on `900101`. Verify `AudioMiniPlayerBar` glides in above standard iPhone bottom bar (`58pt`) vs. Duo (`8pt`) with zero overlap on toolbar buttons, and verify Feed / Reader / Comments bottom scroll margins keep final items readable above the player.
- [ ] **QA-09.2 Transport, Timeline, Speed & Sleep Timer**: Test Play/Pause toggle, Previous/Next paragraph buttons, scrubbing `AudioScrubbableTimeline`, cycling playback speed (`1×`, `1.25×`, etc.), and selecting/canceling Sleep Timer presets (`15 min`, `End of Post`, `Turn Off`).
- [ ] **QA-09.3 Live Transcript & Queue Drawer**:
  - Tap transcript toggle (`quote.bubble`) → `AudioLiveTranscriptSection` expands cleanly; tap again to collapse.
  - Queue a second story (`900103`) → tap player header to expand `AudioQueueDrawerSection` (`Up Next`), test `Reorder` edit mode + `Done`, remove single item (`minus.circle.fill`), and `Clear`.
- [ ] **QA-09.4 Return Navigation, Voice Picker & Hide/Restore**:
  - Tap Return button (`arrow.uturn.backward.circle.fill`) → `Return to Post` / `Return to Comments` navigates accurately.
  - Tap Voice Picker button (`person.wave.2`) → `VoicePickerSheet` opens with speed chips and available on-device voices.
  - Dismiss mini-player (`xmark.circle.fill`) → verify toolbar headphones/waveform button restores visibility.
- [ ] **SIM-LIMITED**: Physical audio output quality, AirPods/Bluetooth interruptions, and hardware Lock Screen `MPNowPlayingInfoCenter` controls require physical device verification.

## QA-10: Settings, Storage, Backups, Privacy & About

- [ ] **QA-10.1 Background Downloads & Feeds**: Open Settings → test Cadence picker, Download N Posts stepper, Archive Mode picker, Include Comments toggle + Comment Limit picker, Max PDF Size stepper, Download Embedded Videos toggle + Max Video Size stepper, Wi-Fi/Charging/Predictive/Low Power/Low Data toggles. Under `Feeds to Prefetch`, confirm you **cannot disable the last remaining enabled feed**.
- [ ] **QA-10.2 Storage & Library Actions**: Verify `"Offline Posts"` count + disk usage label, Storage Cap stepper, Strip Trackers toggle, `Enforce Storage Budget Now` feedback, `Clear Offline Posts...` confirmation dialog (`Clear Non-Bookmarked Posts` vs. `Clear All Offline Posts` vs. `Cancel`), `Hide Read Posts` toggle (immediately filters read stories like `900103` out of feed), `Search Timeframe` picker, `Mark All Unread` confirmation dialog.
- [ ] **QA-10.3 Muted Domains, Typography, Highlights & Audio**: Add a domain in `Muted Domains` (trims/lowercases/dedupes), remove it via minus button; open `Highlights & Notes` from Settings; open `Reader Typography & Theme` from Settings; open Audio `Voice` picker & change `Playback Speed`.
- [ ] **QA-10.4 iCloud, Backups & About Docs**:
  - Toggle `iCloud Sync` (reveals `Sync with iCloud Now`; actual CloudKit network sync is **SIM-LIMITED**).
  - Tap `Export Backup` (presents system document exporter for `Threadbare-Backup.json`) and `Restore Backup` (presents JSON document picker).
  - Verify `Privacy Guarantee` shows `0` trackers and `"Data Not Collected"`.
  - Open all three About documents (`Privacy Policy`, `Source Code on GitHub`, `Third-Party Licenses`) in `BundledDocumentReaderSheet` → verify Markdown headings, tables, code blocks, and `Open in Browser` / `Done` controls render cleanly.

## QA-11: Offline Mode & Network Degradation

- [ ] **QA-11.1 Offline Banner & Filter (`--qa-offline`)**: Launch with `--qa-reset --qa-seed-fixtures --qa-offline`. Verify orange `OfflineStatusBannerView` appears with `"Offline Mode"` and `"Show Offline"` CTA; tapping `"Show Offline"` switches filter to `Offline` and hides the CTA.
- [ ] **QA-11.2 Offline Pull-to-Refresh & Comment Refresh**: Pull down to refresh while offline → banner text updates to `"You're offline. Showing saved posts."`. Inside Comments drawer, verify Refresh button is disabled (`Refresh comments unavailable offline`).
- [ ] **QA-11.3 Offline Uncached Actions**: Attempt `Listen Now` on uncached `900110` while offline → `AudioPlaybackNoticePill` appears with offline notice and dismisses cleanly. Open uncached `900110` → displays `"Post Unavailable Offline"` fallback cleanly.

## QA-12: Animations, Transitions, Reduce Motion & Hitch Audit

- [ ] **QA-12.1 Key Animation Visual Checks**: Verify smooth, non-glitchy transitions for: filter pill slide, row sync badge transitions, reader fade-in (no white flash), comment drawer open/expand/side-swap, audio mini-player glide/queue/transcript, and multi-select floating bar.
- [ ] **QA-12.2 Triple-Overlap Stress Case (`D1`, `D3`, `D4`, `D5`)**: Launch with `--qa-reset --qa-seed-fixtures --qa-offline --qa-flight-pack-banner`, start audio playback (expanded queue/transcript), and open either Multi-Select or Comments Drawer simultaneously. Verify no overlapping chrome, unreadable buttons, or cut-off banners.
- [ ] **QA-12.3 Reduce Motion Parity**: Verify reduced-motion paths suppress spring/slide animations cleanly without leaving views stuck off-screen.
- [ ] **QA-12.4 Objective Scroll & Launch Hitch Benchmark**: Run `ThreadbareQA.xctestplan` (`ThreadbareUITests/PerformanceAndHitchUITests`) to verify `XCTMetric` scroll & launch metrics complete with zero timeouts/regressions (optional `xctrace --template 'Animation Hitches'` for deep profiling).

## QA-13: Appearance, Dynamic Type & Accessibility

- [ ] **QA-13.1 Light Mode & Dark Mode Sweep**: Capture and visually inspect Feed, Reader, Comments Drawer, Audio Mini-Player, and Settings in both Light and Dark appearances across `D1` and `D5`. Check contrast, borders, shadows, and reader theme backgrounds.
- [ ] **QA-13.2 Dynamic Type Stress (`AX3` / Extra-Extra-Extra Large)**: Inspect `StoryRowView`, `StoryFeedHeaderBar`, `CommentRowView`, `AudioMiniPlayerBar`, and `SettingsView` at large text sizes — zero overlapping labels, clipped badges, or unreachable buttons.
- [ ] **QA-13.3 Accessibility Hierarchy Audit**: Inspect `DeviceInteractionSynthesize` hierarchy dumps to confirm interactive controls carry meaningful labels/identifiers, `StoryRowView` exposes custom actions (`Open Comments`, `Save for Offline Reading`, `Bookmark Post`, `Listen`), and `CommentTreeView` exposes `"Top-Level Comments"` rotor.

## QA-14: Widgets & Live Activities (`RenderPreview`)

- [ ] **QA-14.1 TopStoriesWidget**: Use `RenderPreview` on `WidgetExtension/TopStoriesWidget.swift` to inspect `.systemSmall`, `.systemMedium`, and `.accessoryRectangular` layouts (zero headline truncation bugs or background clipping).
- [ ] **QA-14.2 FlightPackLiveActivity**: Use `RenderPreview` on `WidgetExtension/FlightPackLiveActivity.swift` to inspect Lock Screen banner and Dynamic Island (Compact, Expanded, Minimal) across all 4 phases (`downloading`, `processing`, `awaitingProcessing`, `complete`).

## QA-15: Stability, Console Hygiene & Live-HN Smoke Pass

- [ ] **QA-15.1 Rapid Navigation Stress**: Rapidly tap across 6+ stories (`900101` → `900102` → `900103` → `900104` → `900105` → `900101`) and toggle Comments/Reader/Web rapidly. Confirm `ReaderWebViewPool` and `ActiveStoryIDBox` prevent stale content bleed or crashes.
- [ ] **QA-15.2 Console Output Audit**: Inspect `GetConsoleOutput` (`oslogSeverity: ["error", "fault"]` + full `stdio`) for Auto Layout constraint breaks, SwiftUI cycles, SQLite busy/lock errors, WebKit crashes, or uncaught exceptions.
- [ ] **QA-15.3 Live-HN Smoke Pass (No Fixtures)**: Launch with `--qa-reset` (no `--qa-seed-fixtures`, no `--qa-offline`), load live `Top` feed, open 1 real external story + its comments, and archive 1 story offline to verify end-to-end live API + Readability extraction still works cleanly.
