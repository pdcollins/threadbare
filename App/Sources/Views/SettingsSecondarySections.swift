import SwiftUI
import UniformTypeIdentifiers

struct SettingsAboutSection: View {
    let onOpenDocument: (BundledAboutDocument) -> Void

    private var appVersionLabel: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }

    var body: some View {
        Section("About") {
            LabeledContent("Version", value: appVersionLabel)
            LabeledContent("License", value: "MPL-2.0 (Open Source)")
            aboutRow("Privacy Policy", document: .privacyPolicy)
            aboutRow("Source Code on GitHub", document: .sourceCode)
            aboutRow("Third-Party Licenses", document: .thirdPartyNotices)
        }
    }

    private func aboutRow(_ title: String, document: BundledAboutDocument) -> some View {
        Button {
            onOpenDocument(document)
        } label: {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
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
                        container.recordDomainMuteChange(domain: clean, isMuted: true)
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
                        container.recordDomainMuteChange(domain: domain, isMuted: false)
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
                let removed = offsets.map { container.downloadSettings.mutedDomains[$0] }
                container.downloadSettings.mutedDomains.remove(atOffsets: offsets)
                for domain in removed {
                    container.recordDomainMuteChange(domain: domain, isMuted: false)
                }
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
