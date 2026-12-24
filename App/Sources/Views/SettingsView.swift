import ArticleArchiver
import AudioReader
import AVFAudio
import HNCore
import OfflineStorage
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppContainer.self) private var container
    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.dismiss) private var dismiss

    @State private var diskUsageBytes: Int64 = 0
    @State private var backupDocument: JSONBackupDocument?
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var showClearArticlesConfirm = false
    @State private var isEnforcingBudget = false
    @State private var isClearingPosts = false
    @State private var storageFeedback: String?
    @State private var showMarkAllUnreadConfirm = false
    @State private var isMarkingAllUnread = false
    @State private var markAllUnreadFeedback: String?
    @State private var showVoicePicker = false
    @State private var showThemeSheet = false
    @State private var activeAboutDocument: BundledAboutDocument?
    @State private var isSyncingCloud = false
    @State private var cloudSyncMessage: String?
    @State private var cloudSyncFailed = false
    @State private var backupFeedback: String?
    @State private var backupFailed = false

    private static let commentLimitChoices = [500, 1_000, 2_500, 5_000, 10_000]

    var body: some View {
        @Bindable var bindable = container
        NavigationStack {
            Form {
                backgroundDownloadsSection(bindable: $bindable)
                storageAndPrivacySection(bindable: $bindable)
                feedsToPrefetchSection
                appleIntelligenceSection(bindable: $bindable)
                readingAndLibrarySection(bindable: $bindable)
                feedAndSearchSection(bindable: $bindable)
                audioReaderSection
                iCloudAndBackupsSection(bindable: $bindable)
                SettingsMutedDomainsSection()

                Section("Privacy Guarantee") {
                    LabeledContent("Third-Party Trackers & Ads", value: "0")
                    LabeledContent("App Store Privacy Label", value: "Data Not Collected")
                }

                SettingsAboutSection { doc in
                    activeAboutDocument = doc
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert("Clear Offline Posts?", isPresented: $showClearArticlesConfirm) {
                Button("Clear Non-Bookmarked Posts", role: .destructive) {
                    Task { await performClearOfflinePosts(preserveBookmarked: true) }
                }
                Button("Clear All Offline Posts", role: .destructive) {
                    Task { await performClearOfflinePosts(preserveBookmarked: false) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Downloaded posts, PDFs, and full pages will be removed from local storage.")
            }
            .alert("Mark All Posts Unread?", isPresented: $showMarkAllUnreadConfirm) {
                Button("Mark All Unread", role: .destructive) {
                    Task { await performMarkAllUnread() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This will reset the read indicator on every post in your library.")
            }
            .fileExporter(
                isPresented: $showExporter,
                document: backupDocument,
                contentType: .json,
                defaultFilename: "Threadbare-Backup.json"
            ) { result in
                switch result {
                case .success:
                    backupFailed = false
                    backupFeedback = "Backup exported successfully."
                case let .failure(error):
                    backupFailed = true
                    backupFeedback = "Export failed: \(error.localizedDescription)"
                }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.json]) { result in
                if case let .success(url) = result {
                    Task {
                        do {
                            try await container.restoreJSONBackup(from: url)
                            backupFailed = false
                            backupFeedback = "Backup restored successfully."
                        } catch {
                            backupFailed = true
                            backupFeedback = "Restore failed: \(error.localizedDescription)"
                        }
                    }
                }
            }
            .sheet(isPresented: $showVoicePicker) {
                VoicePickerSheet()
            }
            .sheet(isPresented: $showThemeSheet) {
                ReaderThemeSheet()
            }
            .sheet(item: $activeAboutDocument) { doc in
                BundledDocumentReaderSheet(document: doc)
            }
            .task {
                container.refreshIntelligenceAvailabilityIfNeeded()
                diskUsageBytes = await container.fileStore.calculateDiskUsageBytes()
            }
        }
    }
}

private extension SettingsView {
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
            Button(role: .destructive) {
                showMarkAllUnreadConfirm = true
            } label: {
                HStack {
                    Text(isMarkingAllUnread ? "Marking All Unread..." : "Mark All Unread")
                    Spacer()
                    if isMarkingAllUnread {
                        ProgressView()
                    }
                }
            }
            .disabled(isMarkingAllUnread)
            if let markAllUnreadFeedback {
                Label(markAllUnreadFeedback, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        } header: {
            Text("Feed & Search")
        } footer: {
            Text("Hide Read Posts applies across all layouts and feeds. Search Timeframe limits front-page search results to recent Hacker News posts.")
        }
    }

    func performMarkAllUnread() async {
        guard !isMarkingAllUnread else { return }
        isMarkingAllUnread = true
        markAllUnreadFeedback = nil
        defer { isMarkingAllUnread = false }
        let updatedCount = (try? await container.repository.markAllUnread()) ?? 0
        ReaderWebViewPool.shared.invalidateAll()
        container.recordLocalReadStateReset()
        container.notifyLibraryChanged()
        container.scheduleAutoCloudSync(delaySeconds: 0.5)
        if updatedCount == 0 {
            markAllUnreadFeedback = "All posts are already unread."
        } else {
            markAllUnreadFeedback = "Marked \(updatedCount) \(updatedCount == 1 ? "post" : "posts") unread."
        }
    }

    func backgroundDownloadsSection(bindable: Bindable<AppContainer>) -> some View {
        Section {
            Picker("Cadence", selection: bindable.downloadSettings.cadence) {
                ForEach(BackgroundCadence.allCases) { cadence in
                    Text(cadence.label).tag(cadence)
                }
            }
            Stepper(
                "Download \(container.downloadSettings.storiesPerSync) Posts",
                value: bindable.downloadSettings.storiesPerSync,
                in: 10...100,
                step: 10
            )
            Picker("Archive Mode", selection: bindable.downloadSettings.archiveMode) {
                ForEach(ArchiveMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            Toggle("Include Comment Threads", isOn: bindable.downloadSettings.includeComments)
            if container.downloadSettings.includeComments {
                Picker("Comment Limit", selection: bindable.downloadSettings.maxCommentsPerStory) {
                    ForEach(Self.commentLimitChoices, id: \.self) { limit in
                        Text(limit >= 10_000 ? "All (up to 10,000)" : "\(limit.formatted()) Comments").tag(limit)
                    }
                }
            }
            Stepper(
                "Max PDF Size: \(container.downloadSettings.maxPDFSizeMB) MB",
                value: bindable.downloadSettings.maxPDFSizeMB,
                in: 10...150,
                step: 5
            )
            Toggle("Download Embedded Videos", isOn: bindable.downloadSettings.enableOfflineVideoDownloads)
            if container.downloadSettings.enableOfflineVideoDownloads {
                Stepper(
                    "Max Video Size: \(container.downloadSettings.maxVideoSizeMB) MB",
                    value: bindable.downloadSettings.maxVideoSizeMB,
                    in: 10...100,
                    step: 5
                )
            }
            Toggle("Wi-Fi Only", isOn: bindable.downloadSettings.wifiOnly)
            Toggle("Charging Only", isOn: bindable.downloadSettings.chargingOnly)
            Toggle("Predictive Prefetch While Reading", isOn: bindable.downloadSettings.enablePredictivePrefetch)
            Toggle("Respect Low Power Mode", isOn: bindable.downloadSettings.respectLowPowerMode)
            Toggle("Respect Low Data Mode", isOn: bindable.downloadSettings.respectLowDataMode)
        } header: {
            Text("Background Downloads")
        } footer: {
            Text("Background downloads save raw posts, images, PDFs, and comments so they are secured even while your phone is locked. Clean Reader formatting and Apple Intelligence processing finish automatically offline whenever you open Threadbare. Wi-Fi Only and Charging Only apply to scheduled background downloads; manual downloads always work on cellular.")
        }
    }

    var currentVoiceName: String {
        if let id = audioReader.selectedVoiceIdentifier,
           let match = audioReader.availableVoicesCache.first(where: { $0.identifier == id }) {
            return match.name
        }
        return audioReader.availableVoicesCache.first?.name ?? "System Default"
    }

    var audioReaderSection: some View {
        Section("Audio Reader") {
            Button {
                showVoicePicker = true
            } label: {
                LabeledContent("Voice", value: currentVoiceName)
                    .foregroundStyle(.primary)
            }
            Picker("Playback Speed", selection: Binding(
                get: { audioReader.playbackSpeedMultiplier },
                set: {
                    audioReader.setPlaybackSpeed($0)
                    container.markSyncedSettingsModified()
                }
            )) {
                ForEach(AudioReaderController.speedPresets, id: \.self) { speed in
                    Text(speed == floor(speed) ? "\(Int(speed))×" : String(format: "%.2g×", speed)).tag(speed)
                }
            }
        }
    }

    func appleIntelligenceSection(bindable: Bindable<AppContainer>) -> some View {
        Section {
            LabeledContent("On-Device Model", value: container.intelligenceAvailability.statusLabel)
            Toggle(
                "Apple Intelligence Processing",
                isOn: bindable.downloadSettings.enableOnDeviceIntelligenceCleaning
            )
            .disabled(!container.intelligenceAvailability.isAvailable)
            if container.downloadSettings.enableOnDeviceIntelligenceCleaning {
                if #available(iOS 27.0, *) {
                    Toggle(
                        "Filter Promo Images & Generate Alt-Text",
                        isOn: bindable.downloadSettings.enableIntelligenceImageFiltering
                    )
                }
            }
        } header: {
            Text("On-Device Apple Intelligence")
        } footer: {
            Text("Runs 100% locally via Apple Foundation Models with zero cloud calls. Never rewrites article prose — only prunes promo junk blocks, normalizes editorial headers, and filters images.")
        }
    }

    var feedsToPrefetchSection: some View {
        Section("Feeds to Prefetch") {
            ForEach(FeedType.allCases) { feed in
                Toggle(feed.displayName, isOn: Binding(
                    get: { container.downloadSettings.feedsToSync.contains(feed) },
                    set: { enabled in
                        if enabled {
                            container.downloadSettings.feedsToSync.insert(feed)
                        } else if container.downloadSettings.feedsToSync.count > 1 {
                            container.downloadSettings.feedsToSync.remove(feed)
                        }
                    }
                ))
            }
        }
    }

    func storageAndPrivacySection(bindable: Bindable<AppContainer>) -> some View {
        Section("Storage & Privacy") {
            LabeledContent("Offline Posts", value: ByteCountFormatter.string(fromByteCount: diskUsageBytes, countStyle: .file))
            Stepper(
                "Storage Cap: \(DownloadSettings.formattedStorageCap(megabytes: container.downloadSettings.maxStorageBudgetMB))",
                value: bindable.downloadSettings.maxStorageBudgetMB,
                in: 100...5_000,
                step: 100
            )
            Toggle("Strip URL Trackers & Block Ads", isOn: bindable.downloadSettings.stripTrackersBeforeArchive)
            Button {
                Task { await performEnforceStorageBudget() }
            } label: {
                HStack {
                    Text(isEnforcingBudget ? "Enforcing Storage Budget..." : "Enforce Storage Budget Now")
                    Spacer()
                    if isEnforcingBudget { ProgressView() }
                }
            }
            .disabled(isEnforcingBudget || isClearingPosts)
            Button(role: .destructive) {
                showClearArticlesConfirm = true
            } label: {
                HStack {
                    Text(isClearingPosts ? "Clearing Offline Posts..." : "Clear Offline Posts...")
                    Spacer()
                    if isClearingPosts { ProgressView() }
                }
            }
            .disabled(isEnforcingBudget || isClearingPosts)
            if let storageFeedback {
                Label(storageFeedback, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        }
    }

    func performEnforceStorageBudget() async {
        guard !isEnforcingBudget else { return }
        isEnforcingBudget = true
        storageFeedback = nil
        defer { isEnforcingBudget = false }
        let before = diskUsageBytes
        try? await container.fileStore.enforceStorageBudget(
            maxBytes: container.downloadSettings.maxStorageBytes,
            database: container.database
        )
        diskUsageBytes = await container.fileStore.calculateDiskUsageBytes()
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
        isClearingPosts = true
        storageFeedback = nil
        defer { isClearingPosts = false }
        try? await container.fileStore.clearAllArchives(database: container.database, preserveBookmarked: preserveBookmarked)
        diskUsageBytes = await container.fileStore.calculateDiskUsageBytes()
        container.notifyLibraryChanged()
        container.scheduleWidgetReload()
        storageFeedback = preserveBookmarked
            ? "Cleared non-bookmarked offline posts."
            : "Cleared all offline posts."
    }

    func iCloudAndBackupsSection(bindable: Bindable<AppContainer>) -> some View {
        Section {
            Toggle("iCloud Sync", isOn: bindable.iCloudSyncEnabled)
            if container.iCloudSyncEnabled {
                Button { triggerManualCloudSync() } label: {
                    HStack {
                        Text(isSyncingCloud ? "Syncing with iCloud..." : "Sync with iCloud Now")
                        Spacer()
                        if isSyncingCloud { ProgressView() }
                    }
                }
                .disabled(isSyncingCloud)
                if let cloudSyncMessage {
                    Label(cloudSyncMessage, systemImage: cloudSyncFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(cloudSyncFailed ? .red : .green)
                } else if let lastSync = container.lastCloudSyncDate {
                    LabeledContent("Last Synced", value: lastSync.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Button("Export Backup") {
                Task {
                    let settingsData = container.encodeCurrentSyncedSettings()
                    if let bundle = try? await container.repository.buildBackupBundle(
                        mutedDomains: container.downloadSettings.mutedDomains,
                        syncedSettingsJSON: settingsData,
                        settingsUpdatedAt: container.localSyncedSettingsUpdatedAt
                    ),
                       let data = try? await container.cloudSync.exportJSONBackup(bundle) {
                        backupDocument = JSONBackupDocument(data: data)
                        showExporter = true
                    }
                }
            }
            Button("Restore Backup") {
                showImporter = true
            }
            if let backupFeedback {
                Label(backupFeedback, systemImage: backupFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(backupFailed ? .red : .green)
            }
        } header: {
            Text("iCloud & Local Backups")
        } footer: {
            Text("iCloud Sync stores your bookmarks, read history, highlights, notes, muted domains, and reading/audio preferences in your private iCloud database. Device-specific storage caps, network limits, and downloaded posts stay local on each device.")
        }
    }

    func triggerManualCloudSync() {
        Task {
            isSyncingCloud = true
            cloudSyncFailed = false
            cloudSyncMessage = nil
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
