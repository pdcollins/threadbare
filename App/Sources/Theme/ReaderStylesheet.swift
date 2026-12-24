import Foundation
import os

enum ReaderStylesheet {
    private static let fontFaceCache = OSAllocatedUnfairLock<[ReaderFontChoice: String]>(initialState: [:])

    static func css(for settings: ReaderTypographySettings) -> String {
        [
            bundledFontFaceCSS(for: settings.font),
            themeVariablesCSS(for: settings),
            mastheadAndBodyCSS(for: settings),
            richContentCSS,
            editorialCardsCSS
        ].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private struct FontFaceSpec {
        let family: String
        let resource: String
        let ext: String
        let mime: String
        let format: String
        let weight: String
        let style: String
    }

    private static func bundledFontFaceCSS(for font: ReaderFontChoice) -> String {
        guard font.isAccessibilityFont else { return "" }
        if let cached = fontFaceCache.withLock({ $0[font] }) {
            return cached
        }
        let specs: [FontFaceSpec]
        switch font {
        case .atkinsonHyperlegible:
            specs = [
                FontFaceSpec(family: "TBAtkinsonHyperlegible", resource: "AtkinsonHyperlegible-Regular", ext: "ttf", mime: "font/ttf", format: "truetype", weight: "400", style: "normal"),
                FontFaceSpec(family: "TBAtkinsonHyperlegible", resource: "AtkinsonHyperlegible-Italic", ext: "ttf", mime: "font/ttf", format: "truetype", weight: "400", style: "italic"),
                FontFaceSpec(family: "TBAtkinsonHyperlegible", resource: "AtkinsonHyperlegible-Bold", ext: "ttf", mime: "font/ttf", format: "truetype", weight: "700", style: "normal"),
                FontFaceSpec(family: "TBAtkinsonHyperlegible", resource: "AtkinsonHyperlegible-BoldItalic", ext: "ttf", mime: "font/ttf", format: "truetype", weight: "700", style: "italic")
            ]
        case .openDyslexic:
            specs = [
                FontFaceSpec(family: "TBOpenDyslexic", resource: "OpenDyslexic-Regular", ext: "otf", mime: "font/otf", format: "opentype", weight: "400", style: "normal"),
                FontFaceSpec(family: "TBOpenDyslexic", resource: "OpenDyslexic-Italic", ext: "otf", mime: "font/otf", format: "opentype", weight: "400", style: "italic"),
                FontFaceSpec(family: "TBOpenDyslexic", resource: "OpenDyslexic-Bold", ext: "otf", mime: "font/otf", format: "opentype", weight: "700", style: "normal"),
                FontFaceSpec(family: "TBOpenDyslexic", resource: "OpenDyslexic-BoldItalic", ext: "otf", mime: "font/otf", format: "opentype", weight: "700", style: "italic")
            ]
        case .lexend:
            specs = [
                FontFaceSpec(family: "TBLexend", resource: "Lexend-Variable", ext: "ttf", mime: "font/ttf", format: "truetype", weight: "100 900", style: "normal")
            ]
        case .systemSans, .newYorkSerif, .sfMono:
            specs = []
        }
        let css = specs.map(makeFontFaceRule).joined(separator: "\n")
        fontFaceCache.withLock { $0[font] = css }
        return css
    }

    private static func makeFontFaceRule(_ spec: FontFaceSpec) -> String {
        guard let url = Bundle.main.url(forResource: spec.resource, withExtension: spec.ext)
            ?? Bundle.main.url(forResource: spec.resource, withExtension: spec.ext, subdirectory: "Fonts"),
              let data = try? Data(contentsOf: url) else {
            return ""
        }
        let encoded = data.base64EncodedString()
        return """
        @font-face {
          font-family: '\(spec.family)';
          src: url('data:\(spec.mime);base64,\(encoded)') format('\(spec.format)');
          font-weight: \(spec.weight);
          font-style: \(spec.style);
          font-display: swap;
        }
        """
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
        let titleFontFamily = settings.font.isAccessibilityFont
            ? settings.font.cssFontFamily
            : "'New York', ui-serif, Georgia, serif"
        let headingOverride = settings.font.isAccessibilityFont
            ? ".tb-body h1, .tb-body h2, .tb-body h3, .tb-body h4 { font-family: \(settings.font.cssFontFamily); }"
            : ""
        return """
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
            font-family: \(titleFontFamily);
            font-size: clamp(1.55rem, 5.2vw, 2.15rem); font-weight: 800;
            line-height: 1.16; letter-spacing: -0.025em; margin: 0 0 10px 0; color: var(--text);
          }
          \(headingOverride)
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
      .tb-table-wrap {
        width: 100%;
        overflow-x: auto;
        -webkit-overflow-scrolling: touch;
        margin: 1.35em 0;
        border: 1px solid var(--hairline);
        border-radius: 12px;
        background: var(--surface);
      }
      table {
        width: 100%;
        min-width: 100%;
        border-collapse: collapse;
        margin: 0;
        font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;
        font-size: 0.84em;
        line-height: 1.4;
      }
      thead th {
        background: color-mix(in srgb, var(--text) 6%, var(--surface));
        font-weight: 700;
        color: var(--text);
        white-space: nowrap;
      }
      th, td {
        border-bottom: 1px solid var(--hairline);
        padding: 10px 12px;
        text-align: left;
        vertical-align: top;
      }
      tr:last-child td { border-bottom: none; }
      hr { border: 0; border-top: 1px solid var(--hairline); margin: 1.8em 0; }
      a { color: var(--accent); text-decoration: underline; text-underline-offset: 3px; text-decoration-thickness: 1px; word-break: break-word; }
      mark.tb-highlight {
        background: color-mix(in srgb, var(--accent) 24%, transparent);
        color: inherit;
        padding: 1px 2px;
        border-radius: 4px;
        transition: background-color 0.35s ease;
      }
      mark.tb-highlight.tb-highlight-focus {
        background: color-mix(in srgb, var(--accent) 52%, transparent);
        box-shadow: 0 0 0 2px color-mix(in srgb, var(--accent) 45%, transparent);
      }
      mark.tb-find-match {
        background: rgba(255, 214, 10, 0.45);
        color: inherit;
        border-radius: 3px;
      }
      mark.tb-find-current {
        background: var(--accent);
        color: #FFFFFF;
        border-radius: 3px;
      }
    """
}
