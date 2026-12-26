import Foundation
import HNCore
import Network
import OfflineStorage

extension OfflineSyncCoordinator {
    /// Checks whether scheduled background downloading is currently allowed by user settings and system state.
    /// Returns a human-readable skip reason if blocked, or `nil` if syncing may proceed.
    public func backgroundPreflightSkipReason(
        settings: DownloadSettings,
        isCharging: Bool
    ) async -> String? {
        if settings.respectLowPowerMode && ProcessInfo.processInfo.isLowPowerModeEnabled {
            return "Skipped (Low Power Mode)"
        }
        if settings.chargingOnly && !isCharging {
            return "Skipped (Charging Only)"
        }
        let snapshot = await currentNetworkSnapshot()
        guard snapshot.isSatisfied else {
            return "Skipped (Offline)"
        }
        if settings.wifiOnly && snapshot.isExpensive {
            return "Skipped (Wi-Fi Only)"
        }
        if settings.respectLowDataMode && snapshot.isConstrained {
            return "Skipped (Low Data Mode)"
        }
        return nil
    }

    func isNetworkPermitted(settings: DownloadSettings) async -> Bool {
        let snapshot = await currentNetworkSnapshot()
        guard snapshot.isSatisfied else { return false }
        if settings.wifiOnly && snapshot.isExpensive { return false }
        if settings.respectLowDataMode && snapshot.isConstrained { return false }
        return true
    }

    func fetchPendingTopStories(
        settings: DownloadSettings,
        refreshFeedsFirst: Bool = false
    ) async throws -> [Story] {
        var targets: [Story] = []
        let feeds = Self.orderedFeedsToSync(from: settings.feedsToSync)
        let feedRefreshLimit = refreshFeedsFirst
            ? max(30, min(settings.storiesPerSync + 20, 120))
            : max(60, settings.storiesPerSync * 2)
        let mutedSet = Set(settings.mutedDomains.map { $0.lowercased() })

        for feed in feeds {
            if Task.isCancelled { break }
            if refreshFeedsFirst {
                let refreshed = try? await refreshFeed(
                    feed,
                    limit: feedRefreshLimit,
                    allowsExpensiveNetworkAccess: !settings.wifiOnly,
                    allowsConstrainedNetworkAccess: !settings.respectLowDataMode
                )
                if let refreshed {
                    targets.append(contentsOf: Self.filterPendingStories(refreshed, settings: settings, mutedSet: mutedSet))
                    continue
                }
            }

            let local = (try? await repository.fetchStories(
                feed: feed,
                hideRead: settings.hideReadStories,
                mutedDomains: settings.mutedDomains,
                limit: feedRefreshLimit
            )) ?? []
            let localPending = local.filter { !$0.offlineStatus.isAvailableOffline && $0.offlineStatus != .downloading }
            if refreshFeedsFirst || localPending.count >= settings.storiesPerSync {
                targets.append(contentsOf: localPending)
            } else {
                let fetched = try await refreshFeed(
                    feed,
                    limit: feedRefreshLimit,
                    allowsExpensiveNetworkAccess: !settings.wifiOnly,
                    allowsConstrainedNetworkAccess: !settings.respectLowDataMode
                )
                targets.append(contentsOf: Self.filterPendingStories(fetched, settings: settings, mutedSet: mutedSet))
            }
        }

        var seen = Set<Int>()
        let deduplicated = targets.filter { seen.insert($0.id).inserted }
        return Array(deduplicated.prefix(settings.storiesPerSync))
    }

    /// Returns enabled feeds in deterministic canonical order (`.top` first) so `Set<FeedType>`
    /// hash randomization never causes background downloads to fill the quota from another feed.
    static func orderedFeedsToSync(from selected: Set<FeedType>) -> [FeedType] {
        guard !selected.isEmpty else { return [.top] }
        return FeedType.allCases.filter { selected.contains($0) }
    }

    private static func filterPendingStories(
        _ stories: [Story],
        settings: DownloadSettings,
        mutedSet: Set<String>
    ) -> [Story] {
        stories.filter { story in
            let isMuted = story.domain.map { mutedSet.contains($0.lowercased()) } ?? false
            return !isMuted
                && (!settings.hideReadStories || !story.isRead)
                && !story.offlineStatus.isAvailableOffline
                && story.offlineStatus != .downloading
        }
    }

    func currentNetworkSnapshot() async -> NetworkSnapshot {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "Threadbare.NetworkPreflight")
            final class ResumeGate: @unchecked Sendable {
                private let lock = NSLock()
                private var didResume = false
                func claim() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !didResume else { return false }
                    didResume = true
                    return true
                }
            }
            let gate = ResumeGate()
            monitor.pathUpdateHandler = { path in
                guard gate.claim() else { return }
                monitor.cancel()
                continuation.resume(returning: NetworkSnapshot(
                    isSatisfied: path.status == .satisfied,
                    isExpensive: path.isExpensive,
                    isConstrained: path.isConstrained
                ))
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 3.0) {
                guard gate.claim() else { return }
                monitor.cancel()
                continuation.resume(returning: NetworkSnapshot(
                    isSatisfied: false,
                    isExpensive: false,
                    isConstrained: false
                ))
            }
        }
    }
}

struct NetworkSnapshot: Sendable {
    let isSatisfied: Bool
    let isExpensive: Bool
    let isConstrained: Bool
}
