import CloudKit
import Foundation
@testable import OfflineStorage
import Testing

private func makeCKError(_ code: CKError.Code, userInfo: [String: Any] = [:]) -> CKError {
    let nsError = NSError(domain: CKErrorDomain, code: code.rawValue, userInfo: userInfo)
    return CKError(_nsError: nsError)
}

@Test func isRecordConflictErrorDetectsDirectAndPartialServerRecordChanged() {
    let directConflict = makeCKError(.serverRecordChanged)
    #expect(PrivateCloudSyncManager.isRecordConflictError(directConflict) == true)

    let partialConflict = makeCKError(
        .partialFailure,
        userInfo: [CKPartialErrorsByItemIDKey: [CKRecord.ID(recordName: "user-metadata-snapshot"): directConflict]]
    )
    #expect(PrivateCloudSyncManager.isRecordConflictError(partialConflict) == true)

    let partialNetwork = makeCKError(
        .partialFailure,
        userInfo: [CKPartialErrorsByItemIDKey: [CKRecord.ID(recordName: "user-metadata-snapshot"): makeCKError(.networkUnavailable)]]
    )
    #expect(PrivateCloudSyncManager.isRecordConflictError(partialNetwork) == false)

    #expect(PrivateCloudSyncManager.isRecordConflictError(makeCKError(.notAuthenticated)) == false)
    #expect(PrivateCloudSyncManager.isRecordConflictError(NSError(domain: "Test", code: 42)) == false)
}

@Test func withConflictRetryRetriesOnlyOnServerRecordChanged() async throws {
    var attempts = 0
    var recordedDelays: [Int] = []

    let result = try await PrivateCloudSyncManager.withConflictRetry(
        maxAttempts: 3,
        retryDelay: { attempt in
            recordedDelays.append(attempt)
        },
        operation: {
            attempts += 1
            if attempts < 3 {
                throw makeCKError(.serverRecordChanged)
            }
            return "synced"
        }
    )
    #expect(result == "synced")
    #expect(attempts == 3)
    #expect(recordedDelays == [1, 2])

    // Non-conflict errors must fail immediately without retrying.
    var nonConflictAttempts = 0
    await #expect(throws: CKError.self) {
        try await PrivateCloudSyncManager.withConflictRetry(
            maxAttempts: 3,
            retryDelay: { _ in },
            operation: {
                nonConflictAttempts += 1
                throw makeCKError(.networkUnavailable)
            }
        )
    }
    #expect(nonConflictAttempts == 1)

    // Exhausting maxAttempts rethrows the final conflict error.
    var exhaustedAttempts = 0
    await #expect(throws: CKError.self) {
        try await PrivateCloudSyncManager.withConflictRetry(
            maxAttempts: 3,
            retryDelay: { _ in },
            operation: {
                exhaustedAttempts += 1
                throw makeCKError(.serverRecordChanged)
            }
        )
    }
    #expect(exhaustedAttempts == 3)
}

@Test @MainActor func cloudSyncCoalescerSerializesAndCoalescesMidFlightTriggers() async throws {
    let coalescer = CloudSyncCoalescer()
    var inFlightCount = 0
    var maxConcurrent = 0
    var totalExecutions = 0
    var firstRunGate: CheckedContinuation<Void, Never>?
    var firstRunStarted: CheckedContinuation<Void, Never>?

    let firstTask = Task { @MainActor in
        try await coalescer.run {
            totalExecutions += 1
            inFlightCount += 1
            maxConcurrent = max(maxConcurrent, inFlightCount)
            defer { inFlightCount -= 1 }
            firstRunStarted?.resume()
            firstRunStarted = nil
            await withCheckedContinuation { continuation in
                firstRunGate = continuation
            }
        }
    }

    await withCheckedContinuation { continuation in
        if totalExecutions > 0 {
            continuation.resume()
        } else {
            firstRunStarted = continuation
        }
    }

    // Queue three additional sync triggers while the first sync is suspended mid-flight.
    let queuedTasks = (0..<3).map { _ in
        Task { @MainActor in
            try await coalescer.run {
                totalExecutions += 1
                inFlightCount += 1
                maxConcurrent = max(maxConcurrent, inFlightCount)
                defer { inFlightCount -= 1 }
                await Task.yield()
            }
        }
    }

    // Let all queued callers enter `coalescer.run` before releasing the first sync.
    await Task.yield()
    await Task.yield()
    firstRunGate?.resume()
    firstRunGate = nil

    try await firstTask.value
    for task in queuedTasks {
        try await task.value
    }

    #expect(maxConcurrent == 1)
    #expect(totalExecutions == 2)
}

@Test @MainActor func cloudSyncCoalescerRunsFollowUpAfterFailedActivePass() async throws {
    enum SampleError: Error { case boom }

    let coalescer = CloudSyncCoalescer()
    var runs = 0
    var firstGate: CheckedContinuation<Void, Never>?
    var startedGate: CheckedContinuation<Void, Never>?

    let failingTask = Task { @MainActor in
        try await coalescer.run {
            runs += 1
            startedGate?.resume()
            startedGate = nil
            await withCheckedContinuation { continuation in
                firstGate = continuation
            }
            throw SampleError.boom
        }
    }

    await withCheckedContinuation { continuation in
        if runs > 0 {
            continuation.resume()
        } else {
            startedGate = continuation
        }
    }

    let followUpTask = Task { @MainActor in
        try await coalescer.run {
            runs += 1
        }
    }

    await Task.yield()
    firstGate?.resume()
    firstGate = nil

    await #expect(throws: SampleError.self) {
        try await failingTask.value
    }
    try await followUpTask.value
    #expect(runs == 2)
}

@Test func syncTombstonesMergeAndPrune() {
    let now = Date.now
    let stale = Date(timeIntervalSinceNow: -45 * 86_400)
    var local = SyncTombstones(unbookmarkedIDs: [601: now, 999: stale], unmutedDomains: ["spam.test": now])
    let remote = SyncTombstones(unbookmarkedIDs: [602: now], deletedHighlightIDs: ["abc": now])
    var merged = local.merged(with: remote)
    merged.prune(olderThan: Date(timeIntervalSinceNow: -30 * 86_400))
    #expect(merged.unbookmarkedIDs[601] != nil)
    #expect(merged.unbookmarkedIDs[602] != nil)
    #expect(merged.unbookmarkedIDs[999] == nil)
    #expect(merged.deletedHighlightIDs["abc"] != nil)
    #expect(merged.unmutedDomains["spam.test"] != nil)
    local.prune(olderThan: Date(timeIntervalSinceNow: -30 * 86_400))
    #expect(local.unbookmarkedIDs[999] == nil)
}
