# Privacy Policy

**Last updated:** December 2026

**Threadbare Reader** is designed from the ground up with zero tracking, zero ads, and zero developer data collection.

## Summary
- **No Analytics or Telemetry:** Threadbare Reader contains no analytics, advertising, fingerprinting, or third-party crash-reporting SDKs.
- **No Developer Backend:** The developer operates no servers and receives no user data.
- **App Store Privacy Label:** **Data Not Collected**.

## Direct Network Connections Made From Your Device
To fetch Hacker News feeds and archive articles for offline reading, the app connects directly from your device to:
- **Official Hacker News APIs:** Firebase HN API (`hacker-news.firebaseio.com`) for feed rankings and item metadata, and the Algolia HN Search API (`hn.algolia.com`) for search and comment trees.
- **Article Publishers You Choose to Read or Archive:** The external URLs linked by Hacker News stories (upgrading `http://` to `https://` whenever supported).
- **Specialized Public Content Endpoints (Only When Archiving Matching Links):**
  - GitHub (`api.github.com` / `raw.githubusercontent.com`) for public repository READMEs.
  - Bluesky (`public.api.bsky.app`) for public Bluesky threads.
  - YouTube (`youtube.com/oembed`, public `youtube.com/watch` metadata, timedtext captions, and `i.ytimg.com` thumbnails) for video metadata, thumbnails, and captions.
  - X / Twitter (`api.fxtwitter.com` with fallback to `publish.twitter.com/oembed`) for public post text, thread context, and media.
  - Shared public AI chat links (Claude / ChatGPT public share pages) when explicitly opened or archived.

## URL Hygiene & Content Blocking
- Known marketing and cross-site tracking query parameters (`utm_*`, `fbclid`, `gclid`, `mc_cid`, `ref`, etc.) are stripped locally before fetching URLs.
- Optional WebKit content-blocking rules strip ad/tracker requests before capturing offline Web archives.

## On-Device Apple Intelligence (Optional)
- If you enable **Apple Intelligence Processing** in Settings on a supported device, all processing runs **100% locally on-device** using Apple Foundation Models. No article content or reading history is ever sent to external AI servers.

## Optional iCloud Sync
- **Off by default.** If you enable **iCloud Sync** in Settings, lightweight metadata (bookmarks, read history, highlights, notes, muted domains, saved external links, and reading/audio preferences) is stored solely in your private Apple iCloud (CloudKit Private Database) container under your Apple Account. The developer has zero access to this data.
- Downloaded posts, images, videos, PDFs, and comment archives stay strictly local on each device.

## Local Storage & Deletion
- All cached offline posts, comments, images, videos, and PDFs are stored locally on your device and can be cleared at any time in **Settings → Storage & Privacy → Clear Offline Posts...**.

## Contact & Source Code
- Threadbare Reader is open source under the **Mozilla Public License 2.0 (MPL-2.0)** at [github.com/pdcollins/threadbare](https://github.com/pdcollins/threadbare).
- Questions or privacy inquiries can be filed via [GitHub Issues](https://github.com/pdcollins/threadbare/issues).
