import Foundation
import WebKit

/// Lightweight built-in WKContentRuleList that strips common ad/tracker scripts
/// *before* creating offline WebArchives — keeping archives smaller, cleaner, and 100% private.
public enum ContentBlockerRules {
    public static let rulesJSON = #"""
    [
      {
        "trigger": { "url-filter": "google-analytics\\.com|googletagmanager\\.com|doubleclick\\.net|googlesyndication\\.com" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "connect\\.facebook\\.net|facebook\\.com/tr|pixel\\.advertising\\.com" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "segment\\.io|mixpanel\\.com|amplitude\\.com|hotjar\\.com|fullstory\\.com|clarity\\.ms" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "adservice\\.|ads\\.|taboola\\.com|outbrain\\.com" },
        "action": { "type": "block" }
      }
    ]
    """#

    @MainActor
    public static func compileRuleList() async -> WKContentRuleList? {
        try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "Threadbare.TrackerBlocker.v1",
            encodedContentRuleList: rulesJSON
        )
    }
}
