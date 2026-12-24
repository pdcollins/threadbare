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

## Keywords (96 / 100 chars)
`hacker news,hn,offline,reader,rss,tech news,articles,audio reader,read later,bookmarks,epub,news`

## Promotional Text (161 / 170 chars)
`Read Hacker News anywhere — flights, subways, or off the grid. Full articles, zoomable images, PDFs, comments, and on-device audio narration cached cleanly offline.`

## Description
Threadbare Reader is a native, privacy-first Hacker News reader built for offline reading on iPhone and iPhone Duo — with zero tracking, zero ads, and no login required.

BUILT FOR FLIGHTS & COMMUTES
- Two-Phase Flight Pack Downloads: Grab Top, Best, New, Ask, Show, or Jobs stories along with full-resolution images, PDFs, and complete comment trees (matching Hacker News ranking) before signal drops.
- Clean Reader + Web Fallback: Distraction-free typography (New York Serif, San Francisco, SF Mono, and Dyslexia-friendly fonts; System, Light, Sepia, Dark, and True Black OLED themes) with tap-to-zoom full-resolution imagery and offline Web fallback.
- Specialized Link Support: Clean offline formatting for GitHub READMEs, Claude & ChatGPT shared conversations, X & Bluesky threads, YouTube summaries, PDFs (including #page links), and optional local HTML5 video caching.

LISTEN HANDS-FREE OFFLINE
- On-device Audio Reader narrates both full articles and nested comment chains with Lock Screen controls, artwork, playback speed presets, interactive scrubbing, and a reorderable queue.

ON-DEVICE APPLE INTELLIGENCE (OPTIONAL)
- Enable local Apple Foundation Models processing on supported devices to prune promo blocks and normalize editorial headers — 100% on-device with zero cloud calls.

NATIVE iOS & iPHONE DUO EXPERIENCE
- Adaptive layouts crafted natively for both standard iPhones and iPhone Duo's folded & unfolded screens.
- Search offline articles and recent HN posts with configurable timeframes, filter by unread/offline/bookmarked, export stories as EPUB books for Apple Books, save links via Share Sheet, and optionally sync bookmarks & highlights privately via your personal iCloud.

PRIVACY BY DESIGN
- Zero trackers, zero ads, zero analytics, and zero developer servers.
- Open source under MPL-2.0.

## App Review Information
- **Sign-in Required:** No (pure read-only Hacker News client; opens HN in your browser if you want to vote or reply).
- **ATS Justification (`NSAllowsArbitraryLoads`):**
  > Threadbare Reader is a Hacker News client and offline web reader that fetches arbitrary user-selected third-party articles linked from Hacker News, some of which remain HTTP-only. The app attempts an HTTPS upgrade first whenever supported before falling back to HTTP.
- **Age Rating Notes:** Select **Unrestricted Web Access: Yes** (loads arbitrary public articles linked from Hacker News).
- **Notes for Reviewer:**
  > No login is required. Tap any story to read in Clean Reader or Web mode, tap the download icon in the toolbar to archive articles + comments for Airplane Mode testing, tap the headphones icon to test offline audio narration, or tap the Share menu to export an EPUB. iCloud Sync in Settings is optional and off by default.
