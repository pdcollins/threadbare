#if canImport(ActivityKit)
import ActivityKit
import Foundation

public enum FlightPackActivityPhase: String, Codable, Hashable, Sendable {
    case downloading
    case processing
    case awaitingProcessing
    case complete
}

/// Single shared ActivityAttributes definition used by both Threadbare and ThreadbareWidgetExtension
/// so ActivityKit resolves an identical module-qualified type across processes.
public struct FlightPackActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        public var phase: FlightPackActivityPhase
        public var completedStories: Int
        public var totalStories: Int
        public var currentTitle: String
        public var usesIntelligence: Bool

        public init(
            phase: FlightPackActivityPhase = .downloading,
            completedStories: Int,
            totalStories: Int,
            currentTitle: String,
            usesIntelligence: Bool = true
        ) {
            self.phase = phase
            self.completedStories = completedStories
            self.totalStories = totalStories
            self.currentTitle = currentTitle
            self.usesIntelligence = usesIntelligence
        }
    }

    public var startedAt: Date

    public init(startedAt: Date = .now) {
        self.startedAt = startedAt
    }
}
#endif
