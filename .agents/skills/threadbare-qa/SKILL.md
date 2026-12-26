---
name: threadbare-qa
description: >-
  On-demand full QA runner for Threadbare Reader on Standard iPhone (iPhone 18 Pro)
  and foldable iPhone Duo simulators. Runs deterministic fixture-based visual,
  functional, animation, accessibility, widget/Live Activity, XCUITest, and
  live-HN smoke QA, producing a structured QA report artifact with screenshots
  and console diagnostics. Use ONLY when the user explicitly requests QA testing.
---

# Threadbare Reader — On-Demand Agent QA Playbook

Run this workflow **only when explicitly requested by the user** (do not run on routine feature edits).

Master checklist reference: `docs/QA_CHECKLIST.md` (`QA-01` through `QA-15`).

---

## Execution Modes

Choose the mode matching the user's request:
- **Full QA Pass (`full`)**: Runs Layer 1 (lint + unit tests), Layer 2 (`ThreadbareQA.xctestplan` XCUITests + scroll metrics), and Layer 3 (interactive Simulator QA across `iPhone 18 Pro` + `iPhone Duo` covering `QA-01`–`QA-15` + `RenderPreview` + Live-HN smoke test).
- **Simulator Visual/Functional Pass (`sim`)**: Runs Layer 3 interactive Simulator QA on both `iPhone 18 Pro` and `iPhone Duo`.
- **Duo Focus Pass (`duo`)**: Runs `D3` (folded `hinge 0`), `D4` (unfolded portrait `hinge 180`), `D5` (unfolded landscape `hinge 180`), and live Fold↔Unfold transitions (`QA-02`, `QA-08`, `QA-09`, `QA-12`).
- **Targeted Feature Pass (`QA-XX`)**: Runs specific checklist sections requested by the user on both `iPhone 18 Pro` and `iPhone Duo`.

---

## Step-by-Step Procedure

### 1. Pre-Flight & Workspace Setup
1. Open the project in Xcode MCP via `XcodeOpenWorkspace` (`/Users/patrick/Developer/threadbare/Threadbare.xcodeproj`) or reuse an already-open workspace from `XcodeListWorkspaces`.
2. Call `XcodeListRunDestinations` to confirm both `iPhone 18 Pro` and `iPhone Duo` simulators are available.
3. If running `full` mode:
   - Run `swiftlint lint --strict` (must be 0 violations).
   - Run `Threadbare.xctestplan` (5 Swift package suites) and `ThreadbareQA.xctestplan` (`ThreadbareUITests`). Record pass/fail counts and performance metrics.

### 2. Deterministic Simulator QA Sessions
Use the `device-interaction` skill guidelines for all simulator interactions.

**Critical Session Rules:**
- **Run Standard iPhone (`iPhone 18 Pro`) and `iPhone Duo` workspace sessions SEQUENTIALLY** (never concurrently on the same `workspaceIdentifier` — Xcode attaches one active workspace debug destination at a time, so starting a second workspace session interrupts the first app's debug process).
- Close each session cleanly with `DeviceInteractionEndSession` before starting the next device's session.
- Delegate each device pass to a dedicated subagent (passing its exact session key and checklist IDs) so long runs keep the main coordinator context clean.

#### Standard Run Configurations
1. **Main Fixture Run** (covers `QA-01`, `QA-02`, `QA-03`, `QA-04`, `QA-05`, `QA-06`, `QA-07`, `QA-08`, `QA-09`, `QA-10`, `QA-12`, `QA-13`, `QA-15.1`):
   - `commandLineArguments`: `["--qa-reset", "--qa-seed-fixtures"]`
2. **Offline + Triple-Overlap Stress Run** (covers `QA-11`, `QA-12.2`):
   - `commandLineArguments`: `["--qa-reset", "--qa-seed-fixtures", "--qa-offline", "--qa-flight-pack-banner"]`
3. **Deep Link Run** (covers `QA-01.2`):
   - `commandLineArguments`: `["--qa-reset", "--qa-seed-fixtures", "--qa-open-url", "threadbare://story/900101"]`
4. **Live-HN Smoke Run** (covers `QA-15.3`):
   - `commandLineArguments`: `["--qa-reset"]`

#### Foldable iPhone Duo Posture Commands (`DeviceInteractionSynthesize`)
- **Folded (`D3`)**: `hinge 0 w 0.5` + `orientation portrait`
- **Unfolded Portrait (`D4`)**: `hinge 180 w 0.5` + `orientation portrait`
- **Unfolded Landscape (`D5`)**: `hinge 180 w 0.5` + `orientation landscapeLeft`
- *(Wait tip: `hinge` animations briefly show SpringBoard's transition overlay — chaining `w 0.5` or taking one follow-up empty capture guarantees a settled screenshot.)*
- **Multi-select gesture**: two-finger pan (`mt [160 280, 220 280] 0.15 [160 440, 220 440] 0.4`)
- **Lightbox pinch zoom**: two-finger spread (`mt [160 400, 220 400] 0.2 [90 400, 290 400] 0.4`)

#### Visual & Hierarchy Verification Rules
- Always capture and read the hierarchy file before interacting; tap `hitPoint` coordinates rather than guessing from screenshots.
- Inspect every captured screenshot for **P2 visual/layout oddities**:
  - Overlapping or clipped text/icons
  - Truncated story titles, metadata, or segmented controls
  - Detached toolbar pills on iPhone Duo side rail
  - White flash / blank WebView after article load or fold/unfold
  - Mini-player or multi-select capsule covering last list row or toolbar buttons
  - Poor contrast in Light, Dark, Sepia, or True Black OLED themes
- After each pass, call `GetConsoleOutput` with `oslogSeverity: ["error", "fault"]` (and check `stdio` for crashes, constraint errors, or uncaught exceptions).

### 3. Widgets & Live Activities (`QA-14`)
Call `RenderPreview` using the Xcode project group paths:
- `WidgetExtension/TopStoriesWidget.swift`
- `WidgetExtension/FlightPackLiveActivity.swift`
Inspect rendered snapshots across `timelineIndexes` (`0..3`) and `View Style` / `Color Scheme` overrides for clipping, overflow, and phase tinting (`orange` downloading → `blue` processing/awaiting → `green` complete).

### 4. Cleanup
1. End all active `DeviceInteraction` sessions via `DeviceInteractionEndSession`.
2. Close any workspace opened headlessly via `XcodeCloseWorkspace` (skip if Xcode was already open by the user).

---

## Required QA Report Artifact Format

Write a Markdown artifact (`qa_report_<YYYY-MM-DD>.md`) in the conversation's artifact directory containing:

1. **Executive Summary**: Overall verdict (`PASS`, `PASS WITH WARNINGS`, `FAIL`), devices/OS tested, commit SHA, automated test summary (`SwiftLint`, 5 unit suites, `ThreadbareUITests`), and counts by severity (`P0`, `P1`, `P2`, `P3`, `Sim-Limited`).
2. **Findings Table (Prioritized P0 → P3)**:
   - ID, Checklist Ref (`QA-XX.Y`), Device/Posture (`D1`–`D5`), Severity, Repro Steps, Expected vs. Actual, Console/Hierarchy Evidence, and Embedded Screenshot (copied into the artifact directory first before embedding).
3. **Checklist Matrix (`QA-01`–`QA-15`)**: Concise Pass / Fail / Sim-Limited / Skipped status per section across Standard iPhone and iPhone Duo.
4. **Console & Performance Summary**: Any OSLog errors/faults, Auto Layout warnings, or `XCTMetric` scroll/launch numbers.
5. **Physical-Device Spot-Check List**: Brief checklist of `SIM-LIMITED` items left for real-hardware verification before release.
