import Foundation

extension ReaderStylesheet {
    static let editorialCardsCSS = """
      /* Themed visual bounding cards for sections, live-blog updates, and social/X posts */
      .tb-card {
        background: var(--surface);
        border: 1px solid var(--hairline);
        border-radius: 16px;
        padding: 16px 18px;
        margin: 1.35em 0;
      }
      .tb-card > :first-child { margin-top: 0; }
      .tb-card > :last-child { margin-bottom: 0; }
      .tb-card h2, .tb-card h3, .tb-card h4 { margin-top: 0.35em; }
      .tb-card figure { margin: 0.9em 0; }

      .tb-live-entry {
        border-left: 3px solid var(--accent);
      }
      .tb-entry-time {
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
        font-size: 12px;
        font-weight: 700;
        letter-spacing: 0.03em;
        color: var(--accent);
        margin-bottom: 8px;
        font-variant-numeric: tabular-nums;
      }

      blockquote.tb-post-card, .tb-post-card {
        background: var(--surface);
        border: 1px solid var(--hairline);
        border-left: 3px solid var(--accent);
        border-radius: 16px;
        padding: 16px 18px;
        margin: 1.35em 0;
        color: var(--text);
      }
      .tb-post-card::before {
        content: "SOCIAL POST";
        display: block;
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
        font-size: 10px;
        font-weight: 700;
        letter-spacing: 0.09em;
        color: var(--muted);
        margin-bottom: 8px;
      }

      /* Dedicated Apple News-style embedded Tweet / X cards */
      blockquote.tb-tweet, .tb-tweet {
        background: var(--surface);
        border: 1px solid var(--hairline);
        border-radius: 16px;
        padding: 16px 18px 14px;
        margin: 1.35em 0;
        color: var(--text);
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
      }
      .tb-tweet-top {
        display: flex;
        align-items: center;
        gap: 11px;
        margin: 0 0 12px 0 !important;
      }
      .tb-tweet-badge {
        width: 36px;
        height: 36px;
        border-radius: 50%;
        background: color-mix(in srgb, var(--accent) 16%, var(--bg));
        border: 1px solid color-mix(in srgb, var(--accent) 32%, transparent);
        color: var(--accent);
        font-size: 15px;
        font-weight: 700;
        display: flex;
        align-items: center;
        justify-content: center;
        flex-shrink: 0;
      }
      .tb-tweet-identity {
        display: flex;
        flex-direction: column;
        min-width: 0;
        flex: 1;
      }
      .tb-tweet-name {
        font-size: 15px;
        font-weight: 700;
        line-height: 1.2;
        color: var(--text);
        overflow: hidden;
        text-overflow: ellipsis;
        white-space: nowrap;
      }
      .tb-tweet-handle {
        font-size: 13px;
        line-height: 1.25;
        color: var(--muted);
        overflow: hidden;
        text-overflow: ellipsis;
        white-space: nowrap;
      }
      .tb-tweet-logo {
        font-size: 17px;
        font-weight: 700;
        color: var(--muted);
        opacity: 0.85;
        flex-shrink: 0;
      }
      .tb-tweet-body {
        font-size: 0.94em;
        line-height: 1.5;
        color: var(--text);
      }
      .tb-tweet-body p { margin: 0 0 0.7em 0; }
      .tb-tweet-body p:last-child { margin-bottom: 0; }
      .tb-tweet-body img { border-radius: 12px; margin: 10px 0 4px; }
      .tb-tweet-meta {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 12px;
        margin: 12px 0 0 0 !important;
        padding-top: 10px;
        border-top: 1px solid var(--hairline);
        font-size: 12px;
      }
      .tb-tweet-date {
        color: var(--muted);
        font-variant-numeric: tabular-nums;
      }
      .tb-tweet-permalink {
        color: var(--accent);
        font-weight: 600;
        text-decoration: none;
        white-space: nowrap;
      }

      /* Themed placeholder cards for stripped videos (YouTube/Vimeo) and interactive widgets (e.g. Magnonatlas) */
      .tb-embed {
        background: var(--surface); border: 1.5px dashed var(--hairline); border-radius: 16px;
        margin: 1.4em 0; min-height: 112px; display: flex; align-items: center; justify-content: center;
        text-align: center; overflow: hidden;
      }
      .tb-embed-link {
        display: flex; flex-direction: column; align-items: center; justify-content: center;
        gap: 6px; width: 100%; padding: 20px 18px; text-decoration: none; color: var(--text);
      }
      .tb-embed-badge {
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
        font-size: 11px; font-weight: 700; letter-spacing: 0.08em; color: var(--accent);
      }
      .tb-embed-title {
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Display', sans-serif;
        font-size: 1.02em; font-weight: 600; line-height: 1.3; color: var(--text); margin: 0 !important;
      }
      .tb-embed-sub {
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
        font-size: 12px; line-height: 1.4; color: var(--muted);
      }
      .tb-chat-thread { display: flex; flex-direction: column; gap: 14px; margin: 0.4em 0 1.4em; }
      .tb-chat-turn {
        margin: 0 !important; padding: 16px 18px; border-radius: 16px;
        border: 1px solid var(--hairline); background: var(--surface);
      }
      .tb-chat-human {
        background: color-mix(in srgb, var(--accent) 8%, var(--surface));
        border-color: color-mix(in srgb, var(--accent) 26%, var(--hairline)); border-left: 3px solid var(--accent);
      }
      .tb-chat-assistant {
        background: var(--surface); border-left: 3px solid color-mix(in srgb, var(--text) 28%, transparent);
      }
      .tb-chat-header { display: flex; align-items: center; gap: 8px; margin-bottom: 10px; }
      .tb-chat-role {
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
        font-size: 11px; font-weight: 700; letter-spacing: 0.08em; text-transform: uppercase; color: var(--muted);
      }
      .tb-chat-human .tb-chat-role { color: var(--accent); }
      .tb-chat-thinking {
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
        font-size: 0.84em;
        line-height: 1.45;
        color: var(--muted);
        background: color-mix(in srgb, var(--bg) 55%, var(--surface));
        border: 1px dashed var(--hairline);
        border-radius: 10px;
        padding: 10px 12px;
        margin-bottom: 10px;
        font-style: italic;
      }
      .tb-chat-body > :first-child { margin-top: 0; }
      .tb-chat-body > :last-child { margin-bottom: 0; }

      /* YouTube offline video summary & metadata cards */
      .tb-yt-card { padding: 0; overflow: hidden; }
      .tb-yt-card img { width: 100%; border-radius: 0; margin: 0; }
      .tb-yt-meta { padding: 14px 18px 16px; display: flex; flex-direction: column; gap: 8px; }
      .tb-yt-note {
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
        font-size: 0.86em; color: var(--muted); margin: 0 !important;
      }
      .tb-yt-watch-btn {
        display: inline-block; align-self: flex-start; margin-top: 4px;
        padding: 8px 14px; border-radius: 10px; background: var(--accent); color: #FFFFFF !important;
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
        font-size: 13px; font-weight: 700; text-decoration: none;
      }
      .tb-yt-summary { border-left: 3px solid var(--accent); }
      .tb-yt-desc p { font-size: 0.92em; line-height: 1.55; }

      /* Connected X/Twitter thread connector, quoted tweet card, and inline offline video player */
      .tb-tweet-thread { display: flex; flex-direction: column; margin: 0.6em 0 1.4em; }
      .tb-tweet-thread .tb-tweet { margin: 0 !important; }
      .tb-tweet-connector {
        width: 2px; height: 22px; margin-left: 35px;
        background: color-mix(in srgb, var(--accent) 45%, var(--hairline));
      }
      .tb-tweet-quote {
        margin-top: 12px; padding: 12px 14px; border-radius: 12px;
        border: 1px solid var(--hairline); background: color-mix(in srgb, var(--bg) 50%, var(--surface));
        font-size: 0.92em;
      }
      .tb-tweet-quote p { margin: 6px 0 0 0; }
      .tb-tweet-stats {
        margin-top: 10px; font-size: 12px; color: var(--muted); font-variant-numeric: tabular-nums;
      }
      figure.tb-video { margin: 1.3em 0; }
      figure.tb-video video {
        width: 100%; max-height: 70vh; border-radius: 14px; background: #000000;
        border: 1px solid var(--hairline);
      }
    """
}
