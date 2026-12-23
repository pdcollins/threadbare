import ArticleArchiver
import Foundation
import Observation

public enum BulkButtonFeedback: Equatable, Sendable {
    case idle
    case checking(progress: Double)
    case upToDate
}

/// Isolated per-story observable wrapper so animating one row's progress ring ONLY invalidates
/// that single 30x30pt badge view — never re-rendering `StoryFeedView`, other rows, or menus.
@MainActor
@Observable
public final class StoryStageBox {
    public var stage: StorySyncStage?
    public var bulkFeedback: BulkButtonFeedback = .idle

    public init(stage: StorySyncStage? = nil) {
        self.stage = stage
    }
}

/// Decouples visual per-row progress animation from real network/processing speed:
/// - Real downloads and offline processing run at 100% full speed without artificial blocking.
/// - Each active story animates independently inside its own `StoryStageBox` at a light 30Hz step
///   (smoothly interpolated on the GPU to 120Hz ProMotion) so scrolling stays completely hitch-free.
@MainActor
public final class StoryStageAnimator {
    public static let minimumFillSeconds: Double = 3.0
    public static let bulkTrackID: Int = -1

    private struct StoryAnimationTrack {
        var displayedStage: StorySyncStage
        var displayedProgress: Double
        var targetStage: StorySyncStage?
        var targetProgress: Double
        var isCompleted: Bool
    }

    private var boxes: [Int: StoryStageBox] = [:]
    private var tracks: [Int: StoryAnimationTrack] = [:]
    private var frameTask: Task<Void, Never>?
    var bulkFeedbackTask: Task<Void, Never>?
    var bulkCheckingStartedAt: Date?
    private var lastFrameDate: Date = .now
    private var onStoryVisuallyCompleted: (() -> Void)?

    public init(onStoryVisuallyCompleted: (() -> Void)? = nil) {
        self.onStoryVisuallyCompleted = onStoryVisuallyCompleted
    }

    public func setCompletionHandler(_ handler: @escaping () -> Void) {
        self.onStoryVisuallyCompleted = handler
    }

    public func box(for storyID: Int) -> StoryStageBox {
        if let existing = boxes[storyID] {
            return existing
        }
        let created = StoryStageBox(stage: tracks[storyID]?.displayedStage)
        boxes[storyID] = created
        return created
    }

    public var bulkBox: StoryStageBox {
        box(for: Self.bulkTrackID)
    }

    public var bulkStage: StorySyncStage? {
        tracks[Self.bulkTrackID]?.displayedStage
    }

    public var isBulkCheckingOrBusy: Bool {
        bulkStage != nil || bulkBox.bulkFeedback != .idle
    }

    public var hasActiveStages: Bool {
        !tracks.isEmpty
    }

    public var activeStoryIDs: [Int] {
        Array(tracks.keys)
    }

    public func currentStage(for storyID: Int) -> StorySyncStage? {
        tracks[storyID]?.displayedStage
    }

    public func reportStage(_ stage: StorySyncStage, for storyID: Int) {
        if var track = tracks[storyID] {
            track.isCompleted = false
            switch (track.displayedStage, stage) {
            case (.downloading, let .downloading(newTarget)):
                track.targetProgress = max(track.targetProgress, newTarget)
            case (.downloading, .downloadedPendingProcessing):
                track.targetProgress = 1.0
                track.targetStage = .downloadedPendingProcessing
            case (.downloading, let .processing(newTarget)):
                track.targetProgress = 1.0
                track.targetStage = .processing(progress: newTarget)
            case (.downloadedPendingProcessing, let .processing(newTarget)):
                track.displayedStage = .processing(progress: 0.02)
                track.displayedProgress = 0.02
                track.targetProgress = max(0.08, newTarget)
                track.targetStage = nil
            case (.processing, let .processing(newTarget)):
                track.targetProgress = max(track.targetProgress, newTarget)
            default:
                track.displayedStage = stage
                track.displayedProgress = Self.initialProgress(for: stage)
                track.targetProgress = Self.targetProgress(for: stage)
                track.targetStage = nil
            }
            tracks[storyID] = track
            boxes[storyID]?.stage = track.displayedStage
        } else {
            let initial = Self.initialProgress(for: stage)
            let target = Self.targetProgress(for: stage)
            let startStage = Self.stageWithProgress(stage, progress: initial)
            tracks[storyID] = StoryAnimationTrack(
                displayedStage: startStage,
                displayedProgress: initial,
                targetStage: nil,
                targetProgress: target,
                isCompleted: false
            )
            boxes[storyID]?.stage = startStage
        }
        ensureDisplayLoopRunning()
    }

    public func reportCompleted(for storyID: Int) {
        guard var track = tracks[storyID] else {
            boxes[storyID]?.stage = nil
            onStoryVisuallyCompleted?()
            return
        }
        track.isCompleted = true
        track.targetProgress = 1.0
        if case .downloadedPendingProcessing = track.displayedStage {
            track.displayedStage = .processing(progress: 0.02)
            track.displayedProgress = 0.02
        }
        tracks[storyID] = track
        boxes[storyID]?.stage = track.displayedStage
        ensureDisplayLoopRunning()
    }

    public func resetAll() {
        frameTask?.cancel()
        frameTask = nil
        bulkFeedbackTask?.cancel()
        bulkFeedbackTask = nil
        bulkCheckingStartedAt = nil
        let ids = Array(tracks.keys)
        tracks.removeAll()
        for id in ids {
            boxes[id]?.stage = nil
        }
        boxes[Self.bulkTrackID]?.stage = nil
        boxes[Self.bulkTrackID]?.bulkFeedback = .idle
    }

    private func ensureDisplayLoopRunning() {
        guard frameTask == nil, !tracks.isEmpty else { return }
        lastFrameDate = .now
        frameTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, !self.tracks.isEmpty {
                // 33ms step (30Hz) with GPU linear interpolation delivers silky 120Hz motion
                // while keeping MainActor overhead negligible during fast scrolling.
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled else { break }
                self.advanceFrames()
            }
            self?.frameTask = nil
        }
    }

    private func advanceFrames() {
        let now = Date.now
        let delta = min(0.10, max(0.008, now.timeIntervalSince(lastFrameDate)))
        lastFrameDate = now
        let step = delta / Self.minimumFillSeconds

        var finishedIDs: [Int] = []
        var anyVisuallyFinished = false

        for storyID in Array(tracks.keys) {
            guard var track = tracks[storyID] else { continue }
            let previous = track.displayedStage
            let didFinish = advanceTrack(&track, step: step)
            if didFinish {
                finishedIDs.append(storyID)
                anyVisuallyFinished = true
            } else {
                tracks[storyID] = track
                if track.displayedStage != previous {
                    boxes[storyID]?.stage = track.displayedStage
                }
            }
        }

        for id in finishedIDs {
            tracks.removeValue(forKey: id)
            boxes[id]?.stage = nil
        }
        if anyVisuallyFinished {
            onStoryVisuallyCompleted?()
        }
    }

    private func advanceTrack(_ track: inout StoryAnimationTrack, step: Double) -> Bool {
        switch track.displayedStage {
        case .downloading:
            if track.displayedProgress < track.targetProgress {
                track.displayedProgress = min(track.targetProgress, track.displayedProgress + step)
                track.displayedStage = .downloading(progress: track.displayedProgress)
            }
            guard track.displayedProgress >= 0.999 else { return false }
            return transitionAfterDownloadComplete(&track)

        case .downloadedPendingProcessing:
            if track.isCompleted {
                track.displayedStage = .processing(progress: 0.02)
                track.displayedProgress = 0.02
                track.targetProgress = 1.0
            }
            return false

        case .processing:
            if track.displayedProgress < track.targetProgress {
                track.displayedProgress = min(track.targetProgress, track.displayedProgress + step)
                track.displayedStage = .processing(progress: track.displayedProgress)
            }
            return track.isCompleted && track.displayedProgress >= 0.999
        }
    }

    private func transitionAfterDownloadComplete(_ track: inout StoryAnimationTrack) -> Bool {
        guard let queuedNext = track.targetStage else { return track.isCompleted }
        track.targetStage = nil
        switch queuedNext {
        case .downloadedPendingProcessing:
            track.displayedStage = .downloadedPendingProcessing
            track.displayedProgress = 0
            track.targetProgress = 0
        case let .processing(procTarget):
            track.displayedStage = .processing(progress: 0.02)
            track.displayedProgress = 0.02
            track.targetProgress = track.isCompleted ? 1.0 : max(0.10, procTarget)
        default:
            track.displayedStage = queuedNext
        }
        return false
    }

    private static func initialProgress(for stage: StorySyncStage) -> Double {
        switch stage {
        case .downloading, .processing: return 0.02
        case .downloadedPendingProcessing: return 0
        }
    }

    private static func targetProgress(for stage: StorySyncStage) -> Double {
        switch stage {
        case let .downloading(progress), let .processing(progress): return max(0.08, progress)
        case .downloadedPendingProcessing: return 0
        }
    }

    private static func stageWithProgress(_ stage: StorySyncStage, progress: Double) -> StorySyncStage {
        switch stage {
        case .downloading: return .downloading(progress: progress)
        case .processing: return .processing(progress: progress)
        case .downloadedPendingProcessing: return .downloadedPendingProcessing
        }
    }
}

public extension StoryStageAnimator {
    /// Shows a smooth 2-second checking progress ring on the bulk download button while checking
    /// whether any stories still need downloading.
    func beginBulkChecking() {
        bulkFeedbackTask?.cancel()
        bulkCheckingStartedAt = .now
        bulkBox.bulkFeedback = .checking(progress: 0.04)
        bulkFeedbackTask = Task { @MainActor [weak self] in
            let steps = 40
            for idx in 1...steps {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, !Task.isCancelled else { return }
                if case .checking = self.bulkBox.bulkFeedback {
                    self.bulkBox.bulkFeedback = .checking(progress: Double(idx) / Double(steps))
                } else {
                    return
                }
            }
        }
    }

    /// Clears the checking state immediately when real downloads/processing begin.
    func transitionBulkCheckingToActiveDownload() {
        bulkFeedbackTask?.cancel()
        bulkFeedbackTask = nil
        bulkCheckingStartedAt = nil
        bulkBox.bulkFeedback = .idle
    }

    /// When all requested articles are already saved offline: finishes the 2s checking fill,
    /// smoothly transitions to a green checkmark for 2s, then returns smoothly to the download icon.
    func finishBulkAlreadyUpToDate() {
        let started = bulkCheckingStartedAt ?? .now
        bulkCheckingStartedAt = nil
        let remainingCheck = max(0, 2.0 - Date.now.timeIntervalSince(started))

        bulkFeedbackTask?.cancel()
        bulkFeedbackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if remainingCheck > 0.05 {
                let startProgress: Double
                if case let .checking(current) = self.bulkBox.bulkFeedback {
                    startProgress = current
                } else {
                    startProgress = 0.08
                }
                let tickCount = max(1, Int((remainingCheck / 0.05).rounded()))
                for step in 1...tickCount {
                    try? await Task.sleep(for: .milliseconds(50))
                    guard !Task.isCancelled else { return }
                    let frac = startProgress + (1.0 - startProgress) * (Double(step) / Double(tickCount))
                    self.bulkBox.bulkFeedback = .checking(progress: min(1.0, frac))
                }
            } else {
                self.bulkBox.bulkFeedback = .checking(progress: 1.0)
                try? await Task.sleep(for: .milliseconds(120))
            }
            guard !Task.isCancelled else { return }
            self.bulkBox.bulkFeedback = .upToDate
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self.bulkBox.bulkFeedback = .idle
            self.bulkFeedbackTask = nil
        }
    }
}
