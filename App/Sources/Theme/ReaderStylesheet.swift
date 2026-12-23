import Foundation

enum ReaderStylesheet {
    static func css(for settings: ReaderTypographySettings) -> String {
        [
            themeVariablesCSS(for: settings),
            mastheadAndBodyCSS(for: settings),
            richContentCSS
        ].joined(separator: "\n")
    }

    private static func themeVariablesCSS(for settings: ReaderTypographySettings) -> String {
        let systemDarkCSS = settings.theme == .system ? """
          @media (prefers-color-scheme: dark) {
            :root {
              --bg: #000000;
              --text: #EDEDEF;
              --muted: #98989F;
              --surface: #141416;
              --hairline: rgba(255,255,255,0.12);
            }
          }
        """ : ""

        return """
          :root {
            color-scheme: light dark;
            --bg: \(settings.theme.backgroundHex);
            --text: \(settings.theme.textHex);
            --muted: \(settings.theme.secondaryTextHex);
            --surface: \(settings.theme.surfaceHex);
            --hairline: \(settings.theme.hairlineHex);
            --accent: #FF6600;
          }
        \(systemDarkCSS)
        """
    }

    private static func mastheadAndBodyCSS(for settings: ReaderTypographySettings) -> String {
        """
          * { box-sizing: border-box; }
          html, body { margin: 0; padding: 0; background-color: var(--bg); color: var(--text); -webkit-text-size-adjust: 100%; }
          body {
            font-family: \(settings.font.cssFontFamily);
            font-size: \(Int(settings.baseFontSizePt))px;
            line-height: \(String(format: "%.2f", settings.lineHeightMultiplier));
            letter-spacing: \(String(format: "%.2f", settings.letterSpacingPt))px;
            padding: 16px 20px 88px; max-width: 720px; margin: 0 auto;
            overflow-wrap: break-word; word-wrap: break-word; -webkit-font-smoothing: antialiased;
          }
          .tb-masthead { margin-bottom: 22px; padding-bottom: 18px; border-bottom: 1px solid var(--hairline); }
          .tb-eyebrow {
            font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
            font-size: 11px; font-weight: 700; letter-spacing: 0.09em; color: var(--accent); margin-bottom: 8px;
          }
          .tb-title {
            font-family: 'New York', ui-serif, Georgia, serif;
            font-size: clamp(1.55rem, 5.2vw, 2.15rem); font-weight: 800;
            line-height: 1.16; letter-spacing: -0.025em; margin: 0 0 10px 0; color: var(--text);
          }
          .tb-deck {
            font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
            font-size: 0.96em; line-height: 1.45; color: var(--muted); margin: 0 0 12px 0;
          }
          .tb-meta { font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif; font-size: 13px; color: var(--muted); }
          .tb-poster-note {
            background: var(--surface); border-left: 3px solid var(--accent); border-radius: 10px;
            padding: 12px 14px; margin: 0 0 22px 0;
            font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif; font-size: 0.88em; line-height: 1.5;
          }
          .tb-note-label { font-size: 10px; font-weight: 700; letter-spacing: 0.08em; color: var(--accent); margin-bottom: 6px; }
          .tb-body > h1:first-child { display: none; }
          .tb-body p { margin: 0 0 1.1em 0; }
        """
    }

    private static let richContentCSS = """
      .tb-body h1, .tb-body h2, .tb-body h3, .tb-body h4 {
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Display', sans-serif;
        line-height: 1.25; letter-spacing: -0.015em; margin: 1.6em 0 0.55em 0;
      }
      .tb-body h2 { font-size: 1.32em; font-weight: 700; }
      .tb-body h3 { font-size: 1.14em; font-weight: 600; }
      figure { margin: 1.4em 0; padding: 0; }
      figure.tb-hero { margin: 0 0 22px 0; }
      img, video { display: block; max-width: 100%; height: auto; border-radius: 12px; margin: 0.9em auto; }
      figcaption {
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
        font-size: 13px; line-height: 1.4; color: var(--muted); margin-top: 8px;
      }
      pre, code { font-family: ui-monospace, 'SF Mono', Menlo, monospace; font-size: 0.85em; }
      code { background: var(--surface); padding: 2px 5px; border-radius: 5px; }
      pre {
        padding: 14px; border-radius: 10px; background: var(--surface);
        border: 1px solid var(--hairline); overflow-x: auto; line-height: 1.45;
      }
      pre code { background: none; padding: 0; }
      blockquote {
        border-left: 3px solid var(--accent); background: var(--surface); border-radius: 0 10px 10px 0;
        margin: 1.2em 0; padding: 12px 16px; color: var(--muted);
      }
      blockquote p:last-child { margin-bottom: 0; }
      ul, ol { padding-left: 1.35em; margin: 0 0 1.1em 0; }
      li { margin-bottom: 0.4em; }
      table { width: 100%; border-collapse: collapse; margin: 1.2em 0; font-size: 0.88em; display: block; overflow-x: auto; }
      th, td { border-bottom: 1px solid var(--hairline); padding: 8px 10px; text-align: left; }
      hr { border: 0; border-top: 1px solid var(--hairline); margin: 1.8em 0; }
      a { color: var(--accent); text-decoration: underline; text-underline-offset: 3px; text-decoration-thickness: 1px; word-break: break-word; }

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

      blockquote.tb-social, .tb-social {
        background: var(--surface);
        border: 1px solid var(--hairline);
        border-left: 3px solid var(--accent);
        border-radius: 16px;
        padding: 16px 18px;
        margin: 1.35em 0;
        color: var(--text);
      }
      .tb-social::before {
        content: "SOCIAL POST";
        display: block;
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
        font-size: 10px;
        font-weight: 700;
        letter-spacing: 0.09em;
        color: var(--muted);
        margin-bottom: 8px;
      }

      /* Themed placeholder cards for stripped videos (YouTube/Vimeo) and interactive widgets (e.g. Magnonatlas) */
      .tb-embed {
        background: var(--surface);
        border: 1.5px dashed var(--hairline);
        border-radius: 16px;
        margin: 1.4em 0;
        min-height: 112px;
        display: flex;
        align-items: center;
        justify-content: center;
        text-align: center;
        overflow: hidden;
      }
      .tb-embed-link {
        display: flex;
        flex-direction: column;
        align-items: center;
        justify-content: center;
        gap: 6px;
        width: 100%;
        padding: 20px 18px;
        text-decoration: none;
        color: var(--text);
      }
      .tb-embed-badge {
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
        font-size: 11px;
        font-weight: 700;
        letter-spacing: 0.08em;
        color: var(--accent);
      }
      .tb-embed-title {
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Display', sans-serif;
        font-size: 1.02em;
        font-weight: 600;
        line-height: 1.3;
        color: var(--text);
        margin: 0 !important;
      }
      .tb-embed-sub {
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
        font-size: 12px;
        line-height: 1.4;
        color: var(--muted);
      }
    """
}
