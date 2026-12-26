#if DEBUG
import Foundation

/// Parses optional DEBUG-only launch arguments for deterministic Simulator & XCUITest QA runs.
/// Ignored completely in Release builds.
public struct QALaunchConfiguration: Sendable, Equatable {
    public let resetState: Bool
    public let seedFixtures: Bool
    public let forceOffline: Bool
    public let showFlightPackBanner: Bool
    public let seedShareQueue: Bool
    public let initialDeepLinkURL: URL?

    public var isActive: Bool {
        resetState || seedFixtures || forceOffline || showFlightPackBanner || seedShareQueue || initialDeepLinkURL != nil
    }

    public static let current = QALaunchConfiguration.parse(ProcessInfo.processInfo.arguments)

    public static func parse(_ arguments: [String]) -> QALaunchConfiguration {
        let argSet = Set(arguments)
        var deepLinkURL: URL?
        if let flagIndex = arguments.firstIndex(of: "--qa-open-url"),
           arguments.indices.contains(flagIndex + 1) {
            deepLinkURL = URL(string: arguments[flagIndex + 1])
        }
        return QALaunchConfiguration(
            resetState: argSet.contains("--qa-reset"),
            seedFixtures: argSet.contains("--qa-seed-fixtures"),
            forceOffline: argSet.contains("--qa-offline"),
            showFlightPackBanner: argSet.contains("--qa-flight-pack-banner"),
            seedShareQueue: argSet.contains("--qa-seed-share-queue"),
            initialDeepLinkURL: deepLinkURL
        )
    }
}
#endif
