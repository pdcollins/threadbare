import ArticleArchiver
import HNCore
import OfflineStorage
import SwiftUI

extension SettingsView {
    func readingAndLibrarySection(bindable: Bindable<AppContainer>) -> some View {
        Section {
            NavigationLink {
                HighlightsListView { storyID, quote in
                    container.navigateToStory(id: storyID, openComments: false, targetHighlightQuote: quote)
                    dismiss()
                }
            } label: {
                Label("Highlights & Notes", systemImage: "highlighter")
            }
            Button { showThemeSheet = true } label: {
                LabeledContent {
                    Text("\(container.typography.theme.label) · \(Int(container.typography.baseFontSizePt))pt")
                } label: {
                    Label("Reader Typography & Theme", systemImage: "textformat.size").foregroundStyle(.primary)
                }
            }
            Toggle("Open In-App Links in Reader", isOn: bindable.downloadSettings.openLinksInAppReader)
        } header: {
            Text("Reading & Library")
        } footer: {
            Text("Opens links tapped inside posts and comments in Threadbare's built-in Reader instead of Safari. Hacker News links always open in Threadbare.")
        }
    }

    func feedAndSearchSection(bindable: Bindable<AppContainer>) -> some View {
        Section {
            Toggle("Hide Read Posts", isOn: bindable.downloadSettings.hideReadStories)
            Picker("Search Timeframe", selection: bindable.downloadSettings.searchLookbackWindow) {
                ForEach(SearchLookbackWindow.allCases) { window in
                    Text(window.label).tag(window)
                }
            }
            Button(role: .destructive) { showMarkAllUnreadConfirm = true } label: {
                HStack {
                    Text(isMarkingAllUnread ? "Marking All Unread..." : "Mark All Unread")
                    Spacer()
                    if isMarkingAllUnread { ProgressView() }
                }
            }
            .disabled(isMarkingAllUnread)
            if let markAllUnreadFeedback {
                Label(markAllUnreadFeedback, systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
            }
        } header: { Text("Feed & Search") } footer: {
            Text("Hide Read Posts applies across all layouts and feeds. Search Timeframe limits front-page search results to recent Hacker News posts.")
        }
    }

    func performMarkAllUnread() async {
        guard !isMarkingAllUnread else { return }
        isMarkingAllUnread = true; markAllUnreadFeedback = nil
        defer { isMarkingAllUnread = false }
        let updatedCount = (try? await container.repository.markAllUnread()) ?? 0
        ReaderWebViewPool.shared.invalidateAll()
        container.recordLocalReadStateReset()
        container.notifyLibraryChanged()
        container.scheduleAutoCloudSync(delaySeconds: 0.5)
        markAllUnreadFeedback = updatedCount == 0
            ? "All posts are already unread."
            : "Marked \(updatedCount) \(updatedCount == 1 ? "post" : "posts") unread."
    }

    func performEnforceStorageBudget() async {
        guard !isEnforcingBudget else { return }
        isEnforcingBudget = true; storageFeedback = nil
        defer { isEnforcingBudget = false }
        let before = diskUsageBytes
        try? await container.fileStore.enforceStorageBudget(maxBytes: container.downloadSettings.maxStorageBytes, database: container.database)
        diskUsageBytes = await container.fileStore.calculateDiskUsageBytes()
        offlineStoryCount = await container.repository.fetchOfflineReadyStoryCount()
        container.notifyLibraryChanged()
        if diskUsageBytes < before {
            let freed = ByteCountFormatter.string(fromByteCount: before - diskUsageBytes, countStyle: .file)
            storageFeedback = "Freed \(freed) to stay within storage cap."
        } else {
            storageFeedback = "Storage is already within your cap."
        }
    }

    func performClearOfflinePosts(preserveBookmarked: Bool) async {
        guard !isClearingPosts else { return }
        isClearingPosts = true; storageFeedback = nil
        defer { isClearingPosts = false }
        try? await container.fileStore.clearAllArchives(database: container.database, preserveBookmarked: preserveBookmarked)
        ReaderWebViewPool.shared.invalidateAll()
        if !preserveBookmarked {
            await SpotlightIndexer.removeAll()
        }
        diskUsageBytes = await container.fileStore.calculateDiskUsageBytes()
        offlineStoryCount = await container.repository.fetchOfflineReadyStoryCount()
        container.notifyLibraryChanged()
        container.scheduleWidgetReload()
        storageFeedback = preserveBookmarked ? "Cleared non-bookmarked offline posts." : "Cleared all offline posts."
    }

    func prepareBackupExport() async {
        do {
            let settingsData = container.encodeCurrentSyncedSettings()
            let bundle = try await container.repository.buildBackupBundle(
                mutedDomains: container.downloadSettings.mutedDomains,
                syncedSettingsJSON: settingsData,
                settingsUpdatedAt: container.localSyncedSettingsUpdatedAt
            )
            let data = try await container.cloudSync.exportJSONBackup(bundle)
            backupDocument = JSONBackupDocument(data: data)
            showExporter = true
        } catch {
            backupFailed = true
            backupFeedback = "Export failed: \(error.localizedDescription)"
        }
    }

    func triggerManualCloudSync() {
        guard !isSyncingCloud else { return }
        isSyncingCloud = true; cloudSyncFailed = false; cloudSyncMessage = nil
        Task {
            defer { isSyncingCloud = false }
            do {
                try await container.syncWithPrivateCloud()
                cloudSyncMessage = "Synced just now"
            } catch {
                cloudSyncFailed = true
                cloudSyncMessage = error.localizedDescription
            }
        }
    }
}
