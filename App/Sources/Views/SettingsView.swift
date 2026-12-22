import ArticleArchiver
import AudioReader
import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var settings = DownloadSettings()
    @State private var iCloudSyncEnabled = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Offline Background Downloads") {
                    Picker("Cadence", selection: $settings.cadence) {
                        ForEach(BackgroundCadence.allCases) { cadence in
                            Text(cadence.label).tag(cadence)
                        }
                    }
                    Stepper("Top \(settings.storiesPerSync) Stories", value: $settings.storiesPerSync, in: 10...100, step: 10)
                    Picker("Archive Format", selection: $settings.archiveMode) {
                        ForEach(ArchiveMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    Toggle("Wi-Fi Only", isOn: $settings.wifiOnly)
                    Toggle("Charging Only", isOn: $settings.chargingOnly)
                    Toggle("Respect Low Power Mode", isOn: $settings.respectLowPowerMode)
                }

                Section("Storage & Privacy") {
                    Stepper("Storage Cap: \(settings.maxStorageBudgetMB) MB", value: $settings.maxStorageBudgetMB, in: 100...2000, step: 100)
                    Toggle("Strip URL Trackers & Block Ads", isOn: $settings.stripTrackersBeforeArchive)
                    Toggle("Opt-In iCloud Private Sync (Metadata Only)", isOn: $iCloudSyncEnabled)
                }

                Section("About") {
                    LabeledContent("Tracking & Analytics", value: "None (0 SDKs)")
                    LabeledContent("App Privacy Label", value: "Data Not Collected")
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
