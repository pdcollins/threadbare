import ActivityKit
import Foundation

/// Live Activity & Dynamic Island progress attributes for user-initiated Flight Pack downloads.
public struct FlightPackActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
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
