# Privacy Policy

**Threadbare Reader** is designed from the ground up with zero tracking, zero ads, and zero data collection.

- **No Analytics or Telemetry:** We do not embed any analytics, advertising, or third-party crash-reporting SDKs.
- **No Developer Backend:** The app connects directly from your device to the public Hacker News Firebase API (`hacker-news.firebaseio.com`), the Algolia HN Search API (`hn.algolia.com`), and the external article URLs you choose to view or archive offline.
- **URL Hygiene:** Known tracking query parameters (`utm_*`, `fbclid`, `gclid`, etc.) are stripped locally before fetching articles.
- **Optional iCloud Sync:** If you explicitly enable iCloud Sync in Settings, lightweight metadata (bookmarks, read state, highlights, and preferences) is stored exclusively in your private Apple iCloud (CloudKit Private Database) container. The developer has no access to this data.
- **Local Storage:** Offline article archives and comment threads remain strictly on your device and can be deleted at any time in Settings.
