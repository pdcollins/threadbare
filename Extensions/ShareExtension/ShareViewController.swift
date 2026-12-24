import OfflineStorage
import Social
import UniformTypeIdentifiers

/// Saves any shared URL from Safari or Messages into the shared App Group SQLite queue
/// so Threadbare Reader archives it immediately on next launch or background wake.
final class ShareViewController: SLComposeServiceViewController {
    override func isContentValid() -> Bool { true }

    override func didSelectPost() {
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let urlProvider = items
            .compactMap(\.attachments)
            .joined()
            .first(where: { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) })
        guard let provider = urlProvider else {
            extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
            return
        }

        let noteTitle = contentText?.trimmingCharacters(in: .whitespacesAndNewlines)
        provider.loadItem(forTypeIdentifier: UTType.url.identifier) { [weak self] data, _ in
            let sharedURL: URL?
            if let directURL = data as? URL {
                sharedURL = directURL
            } else if let rawData = data as? Data {
                sharedURL = URL(dataRepresentation: rawData, relativeTo: nil)
            } else if let rawString = data as? String {
                sharedURL = URL(string: rawString.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                sharedURL = nil
            }
            Task { @MainActor [weak self] in
                if let url = sharedURL,
                   let scheme = url.scheme?.lowercased(),
                   scheme == "http" || scheme == "https" {
                    let mainBundleID = Bundle.main.bundleIdentifier?.replacingOccurrences(of: ".ShareExtension", with: "") ?? "com.example.threadbare"
                    if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.\(mainBundleID)"),
                       let database = try? DatabaseManager(databaseURL: groupURL.appendingPathComponent("threadbare.sqlite")) {
                        let repo = StoryRepository(database: database)
                        try? await repo.enqueueSharedURL(url, title: (noteTitle?.isEmpty == false) ? noteTitle : nil)
                    }
                }
                self?.extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
            }
        }
    }
}
