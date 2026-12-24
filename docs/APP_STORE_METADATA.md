# App Store Connect Submission Metadata — Threadbare Reader v1.0.0

## App Information
- **App Store Name:** `Threadbare Reader`
- **Home Screen Display Name (`CFBundleDisplayName`):** `Threadbare`
- **Subtitle (26 / 30 chars):** `Offline Hacker News Reader`
- **Primary Category:** News
- **Secondary Category:** Productivity (or Utilities)
- **Price:** Free
- **Privacy Policy URL:** `https://github.com/pdcollins/threadbare/blob/main/docs/PRIVACY_POLICY.md`
- **Support URL:** `https://github.com/pdcollins/threadbare/issues`
- **Marketing URL:** `https://github.com/pdcollins/threadbare`

## Keywords (98 / 100 chars)
`hn,ycombinator,tech,articles,audio,tts,read later,bookmarks,highlights,epub,commute,flight,privacy`

## Promotional Text (165 / 170 chars)
`Read Hacker News anywhere — flights, subways, or off the grid. Full posts, zoomable images, PDFs, comments, and on-device audio narration downloaded cleanly offline.`

## Description
Threadbare Reader is a native, privacy-first Hacker News reader built for offline reading on iPhone and iPhone Duo — with zero tracking, zero ads, and no login required.

BUILT FOR FLIGHTS & COMMUTES
- Two-Phase Flight Pack Downloads: Download Top, Best, New, Ask, Show, or Jobs posts along with full-resolution images, PDFs, and complete comment trees (matching Hacker News ranking) — even while your screen is locked — then format them cleanly offline automatically whenever you open the app.
- Clean Reader + Web Fallback: Distraction-free typography (New York Serif, San Francisco, SF Mono, Atkinson Hyperlegible, OpenDyslexic, and Lexend; System, Light, Sepia, Dark, and True Black OLED themes) with tap-to-zoom full-resolution imagery and isolated offline Web fallback.
- Specialized Link Support: Clean offline formatting for GitHub READMEs, Claude & ChatGPT shared conversations, X & Bluesky threads, YouTube summaries, PDFs (including #page links), and optional local HTML5 video caching.

LISTEN HANDS-FREE OFFLINE
- On-device Audio Reader narrates both full posts and nested comment chains with Lock Screen controls, artwork, playback speed presets, interactive scrubbing, auto-scrolling follow-along text, and a persistent reorderable queue.

ON-DEVICE APPLE INTELLIGENCE (OPTIONAL)
- Enable local Apple Foundation Models formatting on supported devices to prune promo blocks and normalize editorial headers — 100% on-device while using the app, with zero cloud calls.

NATIVE iOS & iPHONE DUO EXPERIENCE
- Adaptive layouts crafted natively for both standard iPhones and iPhone Duo's folded & unfolded screens.
- Two-finger pan multi-select for batch reading/downloading/cleanup, offline search with configurable timeframes, filter by unread/offline/bookmarked, save in-app links offline, export posts as EPUB books for Apple Books, save links via Share Sheet, and optionally sync bookmarks, highlights, and reading preferences privately via your personal iCloud.

PRIVACY BY DESIGN
- Zero trackers, zero ads, zero analytics, and zero developer servers.
- Open source under MPL-2.0.

## App Review Information
- **Sign-in Required:** No (pure read-only Hacker News client; opens HN in your browser if you want to vote or reply).
- **ATS Justification (`NSAllowsArbitraryLoads`):**
  > Threadbare Reader is a Hacker News client and offline web reader that fetches arbitrary user-selected third-party pages linked from Hacker News, some of which remain HTTP-only. The app attempts an HTTPS upgrade first whenever supported before falling back to HTTP.
- **Age Rating Notes:** Select **Unrestricted Web Access: Yes** (loads arbitrary public pages linked from Hacker News).
- **Notes for Reviewer:**
  > No login is required. Tap any post to read in Clean Reader or Web mode, tap the download icon in the toolbar to download posts + comments for Airplane Mode testing (downloads continue in the background while locked and finish offline Reader formatting automatically when the app is open), tap the headphones icon to test offline audio narration, or tap the Share menu to export an EPUB. iCloud Sync in Settings is optional and off by default.
