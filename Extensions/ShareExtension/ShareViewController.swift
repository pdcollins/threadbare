import OfflineStorage
import Social
import UniformTypeIdentifiers

/// Saves any shared URL from Safari or Messages into the shared App Group SQLite queue
/// so Threadbare Reader archives it immediately on next launch or background wake.
final class ShareViewController: SLComposeServiceViewController {
    override func isContentValid() -> Bool { true }

    override func didSelectPost() {
        guard let item = extensionContext?.inputItems.first as? NSExtensionItem,
              let provider = item.attachments?.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) }) else {
            extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
            return
        }

        let noteTitle = contentText
        provider.loadItem(forTypeIdentifier: UTType.url.identifier) { [weak self] data, _ in
            let sharedURL = data as? URL
            Task { @MainActor [weak self] in
                if let url = sharedURL {
                    let mainBundleID = Bundle.main.bundleIdentifier?.replacingOccurrences(of: ".ShareExtension", with: "") ?? "com.example.threadbare"
                    if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.\(mainBundleID)"),
                       let database = try? DatabaseManager(databaseURL: groupURL.appendingPathComponent("threadbare.sqlite")) {
                        let repo = StoryRepository(database: database)
                        try? await repo.enqueueSharedURL(url, title: noteTitle?.isEmpty == true ? nil : noteTitle)
                    }
                }
                self?.extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
            }
        }
    }
}
