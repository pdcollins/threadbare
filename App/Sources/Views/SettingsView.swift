import ArticleArchiver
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

    var body: some View {
        @Bindable var bindable = container
        NavigationStack {
            Form {
                Section("Offline Background Downloads") {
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
                    Toggle("Wi-Fi Only", isOn: $bindable.downloadSettings.wifiOnly)
                    Toggle("Charging Only", isOn: $bindable.downloadSettings.chargingOnly)
                    Toggle("Respect Low Power Mode", isOn: $bindable.downloadSettings.respectLowPowerMode)
                }

                Section("Storage & Privacy") {
                    LabeledContent("Current Offline Cache", value: ByteCountFormatter.string(fromByteCount: diskUsageBytes, countStyle: .file))
                    Stepper("Storage Cap: \(bindable.downloadSettings.maxStorageBudgetMB) MB", value: $bindable.downloadSettings.maxStorageBudgetMB, in: 100...2000, step: 100)
                    Toggle("Strip URL Trackers & Block Ads", isOn: $bindable.downloadSettings.stripTrackersBeforeArchive)
                    Button("Enforce Storage Budget Now", role: .destructive) {
                        Task {
                            try? await container.fileStore.enforceStorageBudget(
                                maxBytes: container.downloadSettings.maxStorageBytes,
                                database: container.database
                            )
                            diskUsageBytes = await container.fileStore.totalDiskUsageBytes()
                        }
                    }
                }

                Section("Optional iCloud & Local Backups") {
                    Toggle("Opt-In iCloud Private Sync (Metadata Only)", isOn: $bindable.iCloudSyncEnabled)
                    Button("Export JSON Backup to Files / iCloud Drive") {
                        Task {
                            if let bundle = try? await container.repository.buildBackupBundle(mutedDomains: container.downloadSettings.mutedDomains),
                               let data = try? await container.cloudSync.exportJSONBackup(bundle) {
                                backupDocument = JSONBackupDocument(data: data)
                                showExporter = true
                            }
                        }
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
                            }
                        }
                    }
                    ForEach(bindable.downloadSettings.mutedDomains, id: \.self) { domain in
                        Text(domain)
                    }
                    .onDelete { offsets in
                        bindable.downloadSettings.mutedDomains.remove(atOffsets: offsets)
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
            .fileExporter(
                isPresented: $showExporter,
                document: backupDocument,
                contentType: .json,
                defaultFilename: "OfflineHN-Backup.json"
            ) { _ in }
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
