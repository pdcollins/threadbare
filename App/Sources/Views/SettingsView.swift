import ArticleArchiver
import AudioReader
import AVFAudio
import HNCore
import OfflineStorage
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppContainer.self) var container
    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.dismiss) var dismiss

    @State var diskUsageBytes: Int64 = 0
    @State var offlineStoryCount: Int = 0
    @State var backupDocument: JSONBackupDocument?
    @State var showExporter = false
    @State private var showImporter = false
    @State private var showClearArticlesConfirm = false
    @State var isEnforcingBudget = false
    @State var isClearingPosts = false
    @State var storageFeedback: String?
    @State var showMarkAllUnreadConfirm = false
    @State var isMarkingAllUnread = false
    @State var markAllUnreadFeedback: String?
    @State private var showVoicePicker = false
    @State var showThemeSheet = false
    @State private var activeAboutDocument: BundledAboutDocument?
    @State var isSyncingCloud = false
    @State var cloudSyncMessage: String?
    @State var cloudSyncFailed = false
    @State var backupFeedback: String?
    @State var backupFailed = false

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
                        .accessibilityIdentifier("qa.settings.done")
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
                container.refreshBackgroundSyncStatus()
                diskUsageBytes = await container.fileStore.calculateDiskUsageBytes()
                offlineStoryCount = await container.repository.fetchOfflineReadyStoryCount()
                if audioReader.availableVoicesCache.isEmpty {
                    audioReader.warmUpInBackground()
                }
            }
            .onChange(of: container.libraryRevision) { _, _ in
                Task {
                    diskUsageBytes = await container.fileStore.calculateDiskUsageBytes()
                    offlineStoryCount = await container.repository.fetchOfflineReadyStoryCount()
                }
            }
        }
    }
}

private extension SettingsView {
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
            backgroundDownloadConstraintRows(bindable: bindable)
        } header: {
            Text("Background Downloads")
        } footer: {
            Text("Background downloads save raw posts, images, PDFs, and comments so they are secured even while your phone is locked. Clean Reader formatting and Apple Intelligence processing finish automatically offline whenever you open Threadbare. Wi-Fi Only and Charging Only apply to scheduled background downloads; manual downloads always work on cellular.")
        }
    }

    @ViewBuilder
    func backgroundDownloadConstraintRows(bindable: Bindable<AppContainer>) -> some View {
        Toggle("Wi-Fi Only", isOn: bindable.downloadSettings.wifiOnly)
        Toggle("Charging Only", isOn: bindable.downloadSettings.chargingOnly)
        Toggle("Predictive Prefetch While Reading", isOn: bindable.downloadSettings.enablePredictivePrefetch)
        Toggle("Respect Low Power Mode", isOn: bindable.downloadSettings.respectLowPowerMode)
        Toggle("Respect Low Data Mode", isOn: bindable.downloadSettings.respectLowDataMode)
        if container.downloadSettings.cadence != .off {
            LabeledContent("Last Background Sync", value: backgroundSyncSummaryText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    var offlineStorageSummaryText: String {
        let sizeText = ByteCountFormatter.string(fromByteCount: diskUsageBytes, countStyle: .file)
        let noun = offlineStoryCount == 1 ? "post" : "posts"
        return "\(offlineStoryCount) \(noun) · \(sizeText)"
    }

    var backgroundSyncSummaryText: String {
        let status = container.backgroundSyncStatus
        if let error = status.lastScheduleError, status.lastAttemptDate == nil {
            return "Schedule error: \(error)"
        }
        guard let attemptDate = status.lastAttemptDate else {
            return "Waiting for iOS"
        }
        let timeLabel = attemptDate.formatted(date: .abbreviated, time: .shortened)
        if let outcome = status.lastOutcome {
            return "\(timeLabel) · \(outcome)"
        }
        return timeLabel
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
            Toggle("Apple Intelligence Processing", isOn: bindable.downloadSettings.enableOnDeviceIntelligenceCleaning)
                .disabled(!container.intelligenceAvailability.isAvailable)
            if container.downloadSettings.enableOnDeviceIntelligenceCleaning {
                if #available(iOS 27.0, *) {
                    Toggle("Filter Promo Images & Generate Alt-Text", isOn: bindable.downloadSettings.enableIntelligenceImageFiltering)
                        .disabled(!container.intelligenceAvailability.isAvailable)
                }
            }
        } header: { Text("On-Device Apple Intelligence") } footer: {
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
            LabeledContent("Offline Posts", value: offlineStorageSummaryText)
            Stepper(
                "Storage Cap: \(DownloadSettings.formattedStorageCap(megabytes: container.downloadSettings.maxStorageBudgetMB))",
                value: bindable.downloadSettings.maxStorageBudgetMB, in: 100...5_000, step: 100
            )
            Toggle("Strip URL Trackers & Block Ads", isOn: bindable.downloadSettings.stripTrackersBeforeArchive)
            Button { Task { await performEnforceStorageBudget() } } label: {
                HStack {
                    Text(isEnforcingBudget ? "Enforcing Storage Budget..." : "Enforce Storage Budget Now")
                    Spacer()
                    if isEnforcingBudget { ProgressView() }
                }
            }.disabled(isEnforcingBudget || isClearingPosts)
            Button(role: .destructive) { showClearArticlesConfirm = true } label: {
                HStack {
                    Text(isClearingPosts ? "Clearing Offline Posts..." : "Clear Offline Posts...")
                    Spacer()
                    if isClearingPosts { ProgressView() }
                }
            }.disabled(isEnforcingBudget || isClearingPosts)
            if let storageFeedback {
                Label(storageFeedback, systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
            }
        }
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
                }.disabled(isSyncingCloud)
                if let cloudSyncMessage {
                    Label(cloudSyncMessage, systemImage: cloudSyncFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(cloudSyncFailed ? .red : .green)
                } else if let lastSync = container.lastCloudSyncDate {
                    LabeledContent("Last Synced", value: lastSync.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Button("Export Backup") { Task { await prepareBackupExport() } }
            Button("Restore Backup") { showImporter = true }
            if let backupFeedback {
                Label(backupFeedback, systemImage: backupFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(backupFailed ? .red : .green)
            }
        } header: { Text("iCloud & Local Backups") } footer: {
            Text("iCloud Sync stores your bookmarks, read history, highlights, notes, muted domains, and reading/audio preferences in your private iCloud database. Device-specific storage caps, network limits, and downloaded posts stay local on each device.")
        }
    }
}
