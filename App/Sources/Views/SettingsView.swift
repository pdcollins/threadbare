import ArticleArchiver
import HNCore
import OfflineStorage
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss

    @State private var diskUsageBytes: Int64 = 0
    @State private var newMutedDomain = ""
    @State private var backupDocument: JSONBackupDocument?
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var showClearCacheConfirm = false
    @State private var statusBanner: String?

    var body: some View {
        @Bindable var bindable = container
        NavigationStack {
            Form {
                if let statusBanner {
                    Section {
                        Text(statusBanner).font(.caption).foregroundStyle(.secondary)
                    }
                }

                Section {
                    Picker("Cadence", selection: $bindable.downloadSettings.cadence) {
                        ForEach(BackgroundCadence.allCases) { cadence in
                            Text(cadence.label).tag(cadence)
                        }
                    }
                    Stepper("Top \(bindable.downloadSettings.storiesPerSync) Stories", value: $bindable.downloadSettings.storiesPerSync, in: 10...100, step: 10)
                    Picker("Archive Format", selection: $bindable.downloadSettings.archiveMode) {
                        ForEach(ArchiveMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    Toggle("Include Comment Threads", isOn: $bindable.downloadSettings.includeComments)
                    if bindable.downloadSettings.includeComments {
                        Stepper(
                            "Max \(bindable.downloadSettings.maxCommentsPerStory) Comments",
                            value: $bindable.downloadSettings.maxCommentsPerStory,
                            in: 50...500,
                            step: 50
                        )
                    }
                    Stepper(
                        "Max PDF Size: \(bindable.downloadSettings.maxPDFSizeMB) MB",
                        value: $bindable.downloadSettings.maxPDFSizeMB,
                        in: 5...50,
                        step: 5
                    )
                    Toggle("Wi-Fi Only", isOn: $bindable.downloadSettings.wifiOnly)
                    Toggle("Charging Only", isOn: $bindable.downloadSettings.chargingOnly)
                    Toggle("Respect Low Power Mode", isOn: $bindable.downloadSettings.respectLowPowerMode)
                    Toggle("Respect Low Data Mode", isOn: $bindable.downloadSettings.respectLowDataMode)
                } header: {
                    Text("Offline Background Downloads")
                } footer: {
                    Text("iOS schedules background downloads opportunistically based on battery, thermal state, and usage. For exact times (e.g. 7:00 AM daily), attach the Threadbare Reader Shortcut in the Apple Shortcuts app.")
                }

                Section {
                    LabeledContent("On-Device Model", value: ArticleIntelligenceCleaner.availability.statusLabel)
                    Toggle(
                        "Apple Intelligence Article Cleanup",
                        isOn: $bindable.downloadSettings.enableOnDeviceIntelligenceCleaning
                    )
                    .disabled(!ArticleIntelligenceCleaner.availability.isAvailable)
                    if bindable.downloadSettings.enableOnDeviceIntelligenceCleaning {
                        Toggle(
                            "Filter Promo Images & Generate Alt-Text",
                            isOn: $bindable.downloadSettings.enableIntelligenceImageFiltering
                        )
                    }
                } header: {
                    Text("On-Device Apple Intelligence")
                } footer: {
                    Text("Runs 100% locally via Apple Foundation Models with zero cloud calls. Never rewrites article prose — only prunes newsletter/promo junk blocks, normalizes editorial headers, and classifies images for clean reading & VoiceOver.")
                }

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

                Section("Storage & Privacy") {
                    LabeledContent("Current Offline Cache", value: ByteCountFormatter.string(fromByteCount: diskUsageBytes, countStyle: .file))
                    Stepper("Storage Cap: \(bindable.downloadSettings.maxStorageBudgetMB) MB", value: $bindable.downloadSettings.maxStorageBudgetMB, in: 100...2000, step: 100)
                    Toggle("Strip URL Trackers & Block Ads", isOn: $bindable.downloadSettings.stripTrackersBeforeArchive)
                    Button("Enforce Storage Budget Now") {
                        Task {
                            try? await container.fileStore.enforceStorageBudget(
                                maxBytes: container.downloadSettings.maxStorageBytes,
                                database: container.database
                            )
                            diskUsageBytes = await container.fileStore.totalDiskUsageBytes()
                            container.notifyLibraryChanged()
                        }
                    }
                    Button("Clear Offline Cache...", role: .destructive) {
                        showClearCacheConfirm = true
                    }
                }

                Section("Optional iCloud & Local Backups") {
                    Toggle("Opt-In iCloud Private Sync (Metadata Only)", isOn: $bindable.iCloudSyncEnabled)
                    if bindable.iCloudSyncEnabled {
                        Button("Sync with Private iCloud Now") {
                            Task {
                                do {
                                    try await container.syncWithPrivateCloud()
                                    statusBanner = "Private iCloud sync completed."
                                } catch {
                                    statusBanner = "iCloud sync failed: \(error.localizedDescription)"
                                }
                            }
                        }
                    }
                    Button("Export JSON Backup to Files / iCloud Drive") {
                        Task {
                            if let bundle = try? await container.repository.buildBackupBundle(mutedDomains: container.downloadSettings.mutedDomains),
                               let data = try? await container.cloudSync.exportJSONBackup(bundle) {
                                backupDocument = JSONBackupDocument(data: data)
                                showExporter = true
                            }
                        }
                    }
                    Button("Restore from JSON Backup") {
                        showImporter = true
                    }
                }

                Section("Muted Domains") {
                    HStack {
                        TextField("example.com", text: $newMutedDomain)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Add") {
                            let clean = newMutedDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            if !clean.isEmpty && !bindable.downloadSettings.mutedDomains.contains(clean) {
                                bindable.downloadSettings.mutedDomains.append(clean)
                                newMutedDomain = ""
                                container.notifyLibraryChanged()
                            }
                        }
                    }
                    ForEach(bindable.downloadSettings.mutedDomains, id: \.self) { domain in
                        Text(domain)
                    }
                    .onDelete { offsets in
                        bindable.downloadSettings.mutedDomains.remove(atOffsets: offsets)
                        container.notifyLibraryChanged()
                    }
                }

                Section("Privacy Guarantee") {
                    LabeledContent("Third-Party Trackers & Ads", value: "0")
                    LabeledContent("App Store Privacy Label", value: "Data Not Collected")
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert(
                "Clear Offline Cache?",
                isPresented: $showClearCacheConfirm
            ) {
                Button("Clear Non-Bookmarked Cache", role: .destructive) {
                    Task {
                        try? await container.fileStore.clearAllArchives(database: container.database, preserveBookmarked: true)
                        diskUsageBytes = await container.fileStore.totalDiskUsageBytes()
                        container.notifyLibraryChanged()
                        statusBanner = "Cleared non-bookmarked offline cache."
                    }
                }
                Button("Clear All Offline Archives", role: .destructive) {
                    Task {
                        try? await container.fileStore.clearAllArchives(database: container.database, preserveBookmarked: false)
                        diskUsageBytes = await container.fileStore.totalDiskUsageBytes()
                        container.notifyLibraryChanged()
                        statusBanner = "Cleared all offline archives."
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Downloaded articles, PDFs, and WebArchives will be removed from local storage.")
            }
            .fileExporter(
                isPresented: $showExporter,
                document: backupDocument,
                contentType: .json,
                defaultFilename: "Threadbare-Backup.json"
            ) { _ in }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.json]
            ) { result in
                if case let .success(url) = result {
                    Task {
                        do {
                            try await container.restoreJSONBackup(from: url)
                            statusBanner = "Backup restored successfully."
                        } catch {
                            statusBanner = "Restore failed: \(error.localizedDescription)"
                        }
                    }
                }
            }
            .task {
                diskUsageBytes = await container.fileStore.totalDiskUsageBytes()
            }
        }
    }
}

private struct JSONBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
