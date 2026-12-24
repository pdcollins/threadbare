import SwiftUI
import UniformTypeIdentifiers

struct SettingsAboutSection: View {
    private var appVersionLabel: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }

    var body: some View {
        Section("About Threadbare Reader") {
            LabeledContent("Version", value: appVersionLabel)
            LabeledContent("License", value: "MPL-2.0 (Open Source)")
            if let privacyURL = URL(string: "https://github.com/pdcollins/threadbare/blob/main/docs/PRIVACY_POLICY.md") {
                Link("Privacy Policy", destination: privacyURL)
            }
            if let repoURL = URL(string: "https://github.com/pdcollins/threadbare") {
                Link("Source Code on GitHub", destination: repoURL)
            }
            if let noticesURL = URL(string: "https://github.com/pdcollins/threadbare/blob/main/THIRD_PARTY_NOTICES.md") {
                Link("Third-Party Licenses", destination: noticesURL)
            }
        }
    }
}

struct SettingsMutedDomainsSection: View {
    @Environment(AppContainer.self) private var container
    @State private var newMutedDomain = ""

    var body: some View {
        Section("Muted Domains") {
            HStack {
                TextField("example.com", text: $newMutedDomain)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Add") {
                    let clean = newMutedDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !clean.isEmpty && !container.downloadSettings.mutedDomains.contains(clean) {
                        container.downloadSettings.mutedDomains.append(clean)
                        newMutedDomain = ""
                        container.notifyLibraryChanged()
                        container.scheduleAutoCloudSync()
                    }
                }
            }
            ForEach(container.downloadSettings.mutedDomains, id: \.self) { domain in
                HStack {
                    Text(domain)
                    Spacer()
                    Button(role: .destructive) {
                        withAnimation {
                            container.downloadSettings.mutedDomains.removeAll { $0 == domain }
                        }
                        container.notifyLibraryChanged()
                        container.scheduleAutoCloudSync()
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(domain)")
                }
            }
            .onDelete { offsets in
                container.downloadSettings.mutedDomains.remove(atOffsets: offsets)
                container.notifyLibraryChanged()
                container.scheduleAutoCloudSync()
            }
        }
    }
}

struct JSONBackupDocument: FileDocument {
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
