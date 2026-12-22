import SwiftUI

public enum ReaderColorTheme: String, CaseIterable, Codable, Sendable, Identifiable {
    case system
    case light
    case sepia
    case dark
    case trueBlackOLED

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .sepia: "Sepia"
        case .dark: "Dark"
        case .trueBlackOLED: "True Black (OLED)"
        }
    }

    public var backgroundHex: String {
        switch self {
        case .system, .light: "#FFFFFF"
        case .sepia: "#F8F1E3"
        case .dark: "#1C1C1E"
        case .trueBlackOLED: "#000000"
        }
    }

    public var textHex: String {
        switch self {
        case .system, .light: "#1C1C1E"
        case .sepia: "#3B2F23"
        case .dark, .trueBlackOLED: "#F2F2F7"
        }
    }
}

public enum ReaderFontChoice: String, CaseIterable, Codable, Sendable, Identifiable {
    case systemSans
    case newYorkSerif
    case sfMono
    case dyslexiaFriendly

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .systemSans: "San Francisco"
        case .newYorkSerif: "New York Serif"
        case .sfMono: "SF Mono"
        case .dyslexiaFriendly: "Atkinson / OpenDyslexic"
        }
    }

    public var cssFontFamily: String {
        switch self {
        case .systemSans: "-apple-system, BlinkMacSystemFont, sans-serif"
        case .newYorkSerif: "NewYork-Regular, Georgia, serif"
        case .sfMono: "ui-monospace, SFMono-Regular, Menlo, monospace"
        case .dyslexiaFriendly: "'Atkinson Hyperlegible', 'OpenDyslexic', -apple-system, sans-serif"
        }
    }
}

public struct ReaderTypographySettings: Codable, Sendable, Equatable {
    public var theme: ReaderColorTheme = .system
    public var font: ReaderFontChoice = .newYorkSerif
    public var baseFontSizePt: Double = 18
    public var lineHeightMultiplier: Double = 1.65
    public var letterSpacingPt: Double = 0.0

    public init() {}

    public func wrapReaderHTML(title: String, byline: String?, bodyHTML: String) -> String {
        let systemDarkCSS = theme == .system ? """
          @media (prefers-color-scheme: dark) {
            body { background-color: #1C1C1E; color: #F2F2F7; }
          }
        """ : ""
        let safeTitle = Self.escapeHTML(title)
        let bylineHTML = byline.map { "<p><em>\(Self.escapeHTML($0))</em></p>" } ?? ""

        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=3.0" />
        <style>
          :root { color-scheme: light dark; }
          body {
            background-color: \(theme.backgroundHex);
            color: \(theme.textHex);
            font-family: \(font.cssFontFamily);
            font-size: \(Int(baseFontSizePt))px;
            line-height: \(String(format: "%.2f", lineHeightMultiplier));
            letter-spacing: \(String(format: "%.2f", letterSpacingPt))px;
            max-width: 70ch;
            margin: 0 auto;
            padding: 20px 18px 80px;
            word-wrap: break-word;
          }
        \(systemDarkCSS)
          img, figure, video { max-width: 100%; height: auto; border-radius: 8px; }
          pre, code { font-family: ui-monospace, Menlo, monospace; font-size: 0.88em; overflow-x: auto; }
          pre { padding: 12px; border-radius: 8px; background: rgba(128,128,128,0.14); }
          blockquote { border-left: 3px solid #FF6600; margin-left: 0; padding-left: 14px; opacity: 0.9; }
          a { color: #FF6600; }
        </style>
        </head>
        <body>
          <h1>\(safeTitle)</h1>
          \(bylineHTML)
          \(bodyHTML)
        </body>
        </html>
        """
    }

    private static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
