import ArticleArchiver
import AudioReader
import Foundation
import HNCore
import OfflineStorage

/// Tracks local positive re-additions (re-bookmarking, re-reading, re-muting) so newer local actions
/// cleanly supersede older remote CloudKit tombstones across app relaunches.
private struct LocalSyncAdditions: Codable {
    var bookmarkedIDs: [Int: Date] = [:]
    var readIDs: [Int: Date] = [:]
    var mutedDomains: [String: Date] = [:]

    mutating func prune(olderThan cutoff: Date) {
        bookmarkedIDs = bookmarkedIDs.filter { $0.value >= cutoff }
        readIDs = readIDs.filter { $0.value >= cutoff }
        mutedDomains = mutedDomains.filter { $0.value >= cutoff }
    }
}

public struct SyncedAppSettings: Codable, Sendable, Equatable {
    public let typography: ReaderTypographySettings
    public let hideReadStories: Bool
    public let searchLookbackWindow: SearchLookbackWindow
    public let openLinksInAppReader: Bool
    public let stripTrackersBeforeArchive: Bool
    public let feedsToSync: Set<FeedType>
    public let archiveMode: ArchiveMode
    public let includeComments: Bool
    public let maxCommentsPerStory: Int
    public let enablePredictivePrefetch: Bool
    public let enableOnDeviceIntelligenceCleaning: Bool
    public let enableIntelligenceImageFiltering: Bool
    public let playbackSpeedMultiplier: Float
    public let selectedVoiceIdentifier: String?
}

public extension AppContainer {
    private static let tombstonesDefaultsKey = "threadbare.syncTombstones.v1"
    private static let additionsDefaultsKey = "threadbare.syncAdditions.v1"

    func loadSyncTombstones() -> SyncTombstones {
        guard let data = UserDefaults.standard.data(forKey: Self.tombstonesDefaultsKey),
              var decoded = try? JSONDecoder().decode(SyncTombstones.self, from: data) else {
            return SyncTombstones()
        }
        decoded.prune(olderThan: Date(timeIntervalSinceNow: -30 * 86_400))
        return decoded
    }

    func saveSyncTombstones(_ tombstones: SyncTombstones) {
        var pruned = tombstones
        pruned.prune(olderThan: Date(timeIntervalSinceNow: -30 * 86_400))
        if let data = try? JSONEncoder().encode(pruned) {
            UserDefaults.standard.set(data, forKey: Self.tombstonesDefaultsKey)
        }
    }

    private func loadLocalSyncAdditions() -> LocalSyncAdditions {
        guard let data = UserDefaults.standard.data(forKey: Self.additionsDefaultsKey),
              var decoded = try? JSONDecoder().decode(LocalSyncAdditions.self, from: data) else {
            return LocalSyncAdditions()
        }
        decoded.prune(olderThan: Date(timeIntervalSinceNow: -30 * 86_400))
        return decoded
    }

    private func saveLocalSyncAdditions(_ additions: LocalSyncAdditions) {
        var pruned = additions
        pruned.prune(olderThan: Date(timeIntervalSinceNow: -30 * 86_400))
        if let data = try? JSONEncoder().encode(pruned) {
            UserDefaults.standard.set(data, forKey: Self.additionsDefaultsKey)
        }
    }

    func recordBookmarkChange(storyIDs: [Int], isBookmarked: Bool) {
        var tombstones = loadSyncTombstones()
        var additions = loadLocalSyncAdditions()
        let now = Date.now
        for id in storyIDs {
            if isBookmarked {
                tombstones.unbookmarkedIDs.removeValue(forKey: id)
                additions.bookmarkedIDs[id] = now
            } else {
                additions.bookmarkedIDs.removeValue(forKey: id)
                tombstones.unbookmarkedIDs[id] = now
            }
        }
        saveSyncTombstones(tombstones)
        saveLocalSyncAdditions(additions)
    }

    func recordReadChange(storyIDs: [Int], isRead: Bool) {
        var tombstones = loadSyncTombstones()
        var additions = loadLocalSyncAdditions()
        let now = Date.now
        for id in storyIDs {
            if isRead {
                tombstones.unreadIDs.removeValue(forKey: id)
                additions.readIDs[id] = now
            } else {
                additions.readIDs.removeValue(forKey: id)
                tombstones.unreadIDs[id] = now
            }
        }
        saveSyncTombstones(tombstones)
        saveLocalSyncAdditions(additions)
    }

    func recordHighlightsDeleted(ids: [UUID]) {
        var tombstones = loadSyncTombstones()
        for id in ids {
            tombstones.deletedHighlightIDs[id.uuidString] = .now
        }
        saveSyncTombstones(tombstones)
    }

    func recordDomainMuteChange(domain: String, isMuted: Bool) {
        let clean = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return }
        var tombstones = loadSyncTombstones()
        var additions = loadLocalSyncAdditions()
        if isMuted {
            tombstones.unmutedDomains.removeValue(forKey: clean)
            additions.mutedDomains[clean] = .now
        } else {
            additions.mutedDomains.removeValue(forKey: clean)
            tombstones.unmutedDomains[clean] = .now
        }
        saveSyncTombstones(tombstones)
        saveLocalSyncAdditions(additions)
    }

    /// Two-way opt-in CloudKit Private DB merge (fetch remote -> merge locally -> push combined).
    /// Serializes concurrent local triggers (auto + manual) through `cloudSyncCoalescer` and
    /// automatically retries optimistic-locking conflicts (`CKError.serverRecordChanged`) against
    /// the latest server snapshot.
    /// Respects timestamped tombstones AND positive local additions so re-bookmarked/re-read/re-muted
    /// items never get reverted by stale remote tombstones after app relaunch.
    func syncWithPrivateCloud() async throws {
        guard iCloudSyncEnabled else { return }
        autoCloudSyncTask?.cancel()
        autoCloudSyncTask = nil
        try await cloudSyncCoalescer.run { [weak self] in
            guard let self else { return }
            try await self.performCloudSyncWithConflictRetry()
        }
    }

    private func performCloudSyncWithConflictRetry() async throws {
        guard iCloudSyncEnabled else { return }
        try await PrivateCloudSyncManager.withConflictRetry(maxAttempts: 3) {
            try await self.performSingleCloudSyncPass()
        }
    }

    private func performSingleCloudSyncPass() async throws {
        guard iCloudSyncEnabled else { return }
        await cloudSync.setEnabled(true)
        let localReset = localReadStateResetAt
        var effectiveResetAt = localReset
        let localTombstones = loadSyncTombstones()
        let localAdditions = loadLocalSyncAdditions()
        var mergedTombstones = localTombstones

        let fetched = try await cloudSync.fetchMetadataSnapshotForSync()
        if let remote = fetched?.snapshot {
            mergedTombstones = reconcileTombstones(
                local: localTombstones,
                remote: remote.tombstones,
                localAdditions: localAdditions
            )
            if let remoteReset = remote.readStateResetAt, remoteReset > (effectiveResetAt ?? .distantPast) {
                effectiveResetAt = remoteReset
            }
            try await mergeRemoteSnapshot(
                remote,
                localTombstones: localTombstones,
                localAdditions: localAdditions,
                localReset: localReset
            )
        }

        let currentSettingsData = encodeCurrentSyncedSettings()
        let currentSettingsDate = localSyncedSettingsUpdatedAt == .distantPast ? Date.now : localSyncedSettingsUpdatedAt
        let localBundle = try await repository.buildBackupBundle(
            mutedDomains: downloadSettings.mutedDomains,
            syncedSettingsJSON: currentSettingsData,
            settingsUpdatedAt: currentSettingsDate
        )
        try await cloudSync.pushMetadata(
            bookmarkedIDs: localBundle.bookmarkedStoryIDs,
            readStoryIDs: localBundle.readStoryIDs,
            highlights: localBundle.highlights,
            mutedDomains: localBundle.mutedDomains,
            externalLinks: localBundle.externalLinks ?? [],
            tombstones: mergedTombstones,
            syncedSettingsJSON: currentSettingsData,
            settingsUpdatedAt: currentSettingsDate,
            readStateResetAt: effectiveResetAt,
            syncToken: fetched?.syncToken
        )
        saveSyncTombstones(mergedTombstones)
        lastCloudSyncDate = .now
        notifyLibraryChanged()
    }

    func restoreJSONBackup(from url: URL) async throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let bundle = try await cloudSync.importJSONBackup(from: data)
        try await repository.applyRestoredMetadata(
            bookmarkedStoryIDs: bundle.bookmarkedStoryIDs,
            readStoryIDs: bundle.readStoryIDs,
            highlights: bundle.highlights,
            externalLinks: bundle.externalLinks ?? []
        )
        isApplyingCloudSync = true
        defer { isApplyingCloudSync = false }
        for domain in bundle.mutedDomains where !downloadSettings.mutedDomains.contains(domain) {
            downloadSettings.mutedDomains.append(domain)
        }
        if let settingsData = bundle.syncedSettingsJSON,
           let decoded = try? JSONDecoder().decode(SyncedAppSettings.self, from: settingsData) {
            applySyncedSettings(decoded, updatedAt: bundle.settingsUpdatedAt ?? .now)
        }
        notifyLibraryChanged()
    }

    func encodeCurrentSyncedSettings() -> Data? {
        let payload = SyncedAppSettings(
            typography: typography,
            hideReadStories: downloadSettings.hideReadStories,
            searchLookbackWindow: downloadSettings.searchLookbackWindow,
            openLinksInAppReader: downloadSettings.openLinksInAppReader,
            stripTrackersBeforeArchive: downloadSettings.stripTrackersBeforeArchive,
            feedsToSync: downloadSettings.feedsToSync,
            archiveMode: downloadSettings.archiveMode,
            includeComments: downloadSettings.includeComments,
            maxCommentsPerStory: downloadSettings.maxCommentsPerStory,
            enablePredictivePrefetch: downloadSettings.enablePredictivePrefetch,
            enableOnDeviceIntelligenceCleaning: downloadSettings.enableOnDeviceIntelligenceCleaning,
            enableIntelligenceImageFiltering: downloadSettings.enableIntelligenceImageFiltering,
            playbackSpeedMultiplier: audioReader.playbackSpeedMultiplier,
            selectedVoiceIdentifier: audioReader.selectedVoiceIdentifier
        )
        return try? JSONEncoder().encode(payload)
    }
}

private extension AppContainer {
    func reconcileTombstones(
        local: SyncTombstones,
        remote: SyncTombstones,
        localAdditions: LocalSyncAdditions
    ) -> SyncTombstones {
        var merged = local.merged(with: remote)
        for (storyID, addedAt) in localAdditions.bookmarkedIDs {
            if let removedAt = merged.unbookmarkedIDs[storyID], addedAt >= removedAt {
                merged.unbookmarkedIDs.removeValue(forKey: storyID)
            }
        }
        for (storyID, readAt) in localAdditions.readIDs {
            if let unreadAt = merged.unreadIDs[storyID], readAt >= unreadAt {
                merged.unreadIDs.removeValue(forKey: storyID)
            }
        }
        for (domain, mutedAt) in localAdditions.mutedDomains {
            if let unmutedAt = merged.unmutedDomains[domain], mutedAt >= unmutedAt {
                merged.unmutedDomains.removeValue(forKey: domain)
            }
        }
        return merged
    }

    func mergeRemoteSnapshot(
        _ remote: CloudMetadataSnapshot,
        localTombstones: SyncTombstones,
        localAdditions: LocalSyncAdditions,
        localReset: Date?
    ) async throws {
        let syncCutoff = lastCloudSyncDate ?? .distantPast
        let localResetIsNewer = (localReset ?? .distantPast) > remote.updatedAt
        let remoteResetIsNewer = (remote.readStateResetAt ?? .distantPast) > syncCutoff
            && (remote.readStateResetAt ?? .distantPast) > (localReset ?? .distantPast)

        let filteredRemoteBookmarks = remote.bookmarkedIDs.filter { localTombstones.unbookmarkedIDs[$0] == nil }
        let filteredRemoteReads = localResetIsNewer ? [] : remote.readStoryIDs.filter { localTombstones.unreadIDs[$0] == nil }
        let filteredRemoteHighlights = remote.highlights.filter { localTombstones.deletedHighlightIDs[$0.id.uuidString] == nil }
        let filteredRemoteExternalLinks = remote.externalLinks.map { link in
            guard localTombstones.unbookmarkedIDs[link.storyID] != nil else { return link }
            return SyncedExternalLinkRecord(
                storyID: link.storyID, url: link.url, title: link.title,
                isBookmarked: false, isSavedExternal: link.isSavedExternal
            )
        }

        try await repository.applyRestoredMetadata(
            bookmarkedStoryIDs: filteredRemoteBookmarks,
            readStoryIDs: filteredRemoteReads,
            highlights: filteredRemoteHighlights,
            externalLinks: filteredRemoteExternalLinks,
            replaceReadState: remoteResetIsNewer
        )
        await applyRemoteRemovals(remote: remote, syncCutoff: syncCutoff, localAdditions: localAdditions, remoteResetIsNewer: remoteResetIsNewer)
        applyRemoteDomainsAndSettings(remote: remote, syncCutoff: syncCutoff, localTombstones: localTombstones, localAdditions: localAdditions)
    }

    func applyRemoteRemovals(
        remote: CloudMetadataSnapshot,
        syncCutoff: Date,
        localAdditions: LocalSyncAdditions,
        remoteResetIsNewer: Bool
    ) async {
        let remoteUnbookmarked = remote.tombstones.unbookmarkedIDs
            .filter { $0.value > syncCutoff && $0.value > (localAdditions.bookmarkedIDs[$0.key] ?? .distantPast) }
            .map(\.key)
        if !remoteUnbookmarked.isEmpty {
            try? await repository.setStoriesBookmarked(ids: remoteUnbookmarked, isBookmarked: false)
        }
        let remoteUnread = remote.tombstones.unreadIDs
            .filter { $0.value > syncCutoff && $0.value > (localAdditions.readIDs[$0.key] ?? .distantPast) }
            .map(\.key)
        if !remoteUnread.isEmpty {
            try? await repository.markStoriesRead(ids: remoteUnread, isRead: false)
        }
        let remoteDeletedHighlights = remote.tombstones.deletedHighlightIDs
            .filter { $0.value > syncCutoff }
            .compactMap { UUID(uuidString: $0.key) }
        for hid in remoteDeletedHighlights {
            try? await repository.deleteHighlight(id: hid)
        }
        if remoteResetIsNewer, let remoteReset = remote.readStateResetAt {
            UserDefaults.standard.set(remoteReset.timeIntervalSince1970, forKey: "threadbare.readStateResetAt")
        }
    }

    func applyRemoteDomainsAndSettings(
        remote: CloudMetadataSnapshot,
        syncCutoff: Date,
        localTombstones: SyncTombstones,
        localAdditions: LocalSyncAdditions
    ) {
        isApplyingCloudSync = true
        defer { isApplyingCloudSync = false }
        let remoteUnmuted = Set(remote.tombstones.unmutedDomains
            .filter { $0.value > syncCutoff && $0.value > (localAdditions.mutedDomains[$0.key] ?? .distantPast) }
            .map(\.key))
        if !remoteUnmuted.isEmpty {
            downloadSettings.mutedDomains.removeAll { remoteUnmuted.contains($0.lowercased()) }
        }
        for domain in remote.mutedDomains {
            let lower = domain.lowercased()
            if localTombstones.unmutedDomains[lower] == nil && !downloadSettings.mutedDomains.contains(domain) {
                downloadSettings.mutedDomains.append(domain)
            }
        }
        if let remoteSettingsData = remote.syncedSettingsJSON,
           let remoteUpdatedAt = remote.settingsUpdatedAt,
           remoteUpdatedAt > localSyncedSettingsUpdatedAt,
           let decoded = try? JSONDecoder().decode(SyncedAppSettings.self, from: remoteSettingsData) {
            applySyncedSettings(decoded, updatedAt: remoteUpdatedAt)
        }
    }

    func applySyncedSettings(_ settings: SyncedAppSettings, updatedAt: Date) {
        typography = settings.typography
        downloadSettings.hideReadStories = settings.hideReadStories
        downloadSettings.searchLookbackWindow = settings.searchLookbackWindow
        downloadSettings.openLinksInAppReader = settings.openLinksInAppReader
        downloadSettings.stripTrackersBeforeArchive = settings.stripTrackersBeforeArchive
        if !settings.feedsToSync.isEmpty {
            downloadSettings.feedsToSync = settings.feedsToSync
        }
        downloadSettings.archiveMode = settings.archiveMode
        downloadSettings.includeComments = settings.includeComments
        downloadSettings.maxCommentsPerStory = settings.maxCommentsPerStory
        downloadSettings.enablePredictivePrefetch = settings.enablePredictivePrefetch
        downloadSettings.enableOnDeviceIntelligenceCleaning = settings.enableOnDeviceIntelligenceCleaning
        downloadSettings.enableIntelligenceImageFiltering = settings.enableIntelligenceImageFiltering
        audioReader.playbackSpeedMultiplier = settings.playbackSpeedMultiplier
        if let voiceID = settings.selectedVoiceIdentifier {
            audioReader.selectedVoiceIdentifier = voiceID
        }
        UserDefaults.standard.set(updatedAt.timeIntervalSince1970, forKey: "threadbare.syncedSettingsUpdatedAt")
    }
}
