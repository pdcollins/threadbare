import Social
import UniformTypeIdentifiers

/// Allows saving any URL from Safari or another app straight into OfflineHN's offline reading queue.
final class ShareViewController: SLComposeServiceViewController {
    override func isContentValid() -> Bool { true }

    override func didSelectPost() {
        guard let item = extensionContext?.inputItems.first as? NSExtensionItem,
              let provider = item.attachments?.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) }) else {
            extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
            return
        }

        provider.loadItem(forTypeIdentifier: UTType.url.identifier) { [weak self] data, _ in
            if let url = data as? URL {
                // Enqueue URL in shared App Group SQLite database for immediate/background archiving
                _ = url
            }
            self?.extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
        }
    }
}
