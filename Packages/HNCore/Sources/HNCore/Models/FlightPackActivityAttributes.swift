#if canImport(ActivityKit)
import ActivityKit
import Foundation

/// Single shared ActivityAttributes definition used by both Threadbare and ThreadbareWidgetExtension
/// so ActivityKit resolves an identical module-qualified type across processes.
public struct FlightPackActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        public var completedStories: Int
        public var totalStories: Int
        public var currentTitle: String

        public init(completedStories: Int, totalStories: Int, currentTitle: String) {
            self.completedStories = completedStories
            self.totalStories = totalStories
            self.currentTitle = currentTitle
        }
    }

    public var startedAt: Date

    public init(startedAt: Date = .now) {
        self.startedAt = startedAt
    }
}
#endif
