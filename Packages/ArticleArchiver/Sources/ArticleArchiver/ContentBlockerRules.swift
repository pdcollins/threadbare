import Foundation
import WebKit

/// Lightweight built-in WKContentRuleList that strips common ad/tracker scripts
/// *before* creating offline WebArchives — keeping archives smaller, cleaner, and 100% private.
/// Note: WebKit's Content Blocker regex engine does NOT support `|` disjunctions,
/// so every blocked host pattern is serialized as its own rule object.
public enum ContentBlockerRules {
    public static let blockedURLPatterns: [String] = [
        #"google-analytics\.com"#,
        #"googletagmanager\.com"#,
        #"doubleclick\.net"#,
        #"googlesyndication\.com"#,
        #"connect\.facebook\.net"#,
        #"facebook\.com/tr"#,
        #"pixel\.advertising\.com"#,
        #"segment\.io"#,
        #"mixpanel\.com"#,
        #"amplitude\.com"#,
        #"hotjar\.com"#,
        #"fullstory\.com"#,
        #"clarity\.ms"#,
        #"taboola\.com"#,
        #"outbrain\.com"#,
        #"adservice\.google\."#
    ]

    public static var rulesJSON: String {
        let payload: [[String: Any]] = blockedURLPatterns.map { pattern in
            [
                "trigger": ["url-filter": pattern],
                "action": ["type": "block"]
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
              let json = String(bytes: data, encoding: .utf8) else {
            return "[]"
        }
        return json
    }

    @MainActor
    public static func compileRuleList() async -> WKContentRuleList? {
        try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "Threadbare.TrackerBlocker.v2",
            encodedContentRuleList: rulesJSON
        )
    }
}
