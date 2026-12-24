import Foundation
import WebKit

/// Lightweight built-in WKContentRuleList that strips common ad/tracker scripts
/// *before* creating offline WebArchives — keeping archives smaller, cleaner, and 100% private.
/// Note: WebKit's Content Blocker regex engine does NOT support `|` disjunctions,
/// so every blocked host pattern is serialized as its own rule object.
public enum ContentBlockerRules {
    public static let blockedURLPatterns: [String] = [
        #"^https?://([^/]+\.)?google-analytics\.com"#,
        #"^https?://([^/]+\.)?googletagmanager\.com"#,
        #"^https?://([^/]+\.)?doubleclick\.net"#,
        #"^https?://([^/]+\.)?googlesyndication\.com"#,
        #"^https?://([^/]+\.)?connect\.facebook\.net"#,
        #"^https?://([^/]+\.)?facebook\.com/tr"#,
        #"^https?://([^/]+\.)?pixel\.advertising\.com"#,
        #"^https?://([^/]+\.)?segment\.io"#,
        #"^https?://([^/]+\.)?mixpanel\.com"#,
        #"^https?://([^/]+\.)?amplitude\.com"#,
        #"^https?://([^/]+\.)?hotjar\.com"#,
        #"^https?://([^/]+\.)?fullstory\.com"#,
        #"^https?://([^/]+\.)?clarity\.ms"#,
        #"^https?://([^/]+\.)?taboola\.com"#,
        #"^https?://([^/]+\.)?outbrain\.com"#,
        #"^https?://([^/]+\.)?adservice\.google\."#
    ]

    public static var rulesJSON: String {
        let payload: [[String: Any]] = blockedURLPatterns.map { pattern in
            [
                "trigger": [
                    "url-filter": pattern,
                    "load-type": ["third-party"]
                ],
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
            forIdentifier: "Threadbare.TrackerBlocker.v3",
            encodedContentRuleList: rulesJSON
        )
    }
}
