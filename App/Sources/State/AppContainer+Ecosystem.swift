import Foundation
import WidgetKit

public extension AppContainer {
    /// Debounces automatic CloudKit Private DB syncs when iCloud Sync is enabled and online.
    func scheduleAutoCloudSync(delaySeconds: Double = 2.0) {
        guard iCloudSyncEnabled, isOnline else { return }
        autoCloudSyncTask?.cancel()
        autoCloudSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, let self, self.iCloudSyncEnabled, self.isOnline else { return }
            self.autoCloudSyncTask = nil
            try? await self.syncWithPrivateCloud()
        }
    }

    /// Debounces WidgetKit timeline reloads after new stories are archived or cleared offline.
    func scheduleWidgetReload() {
        widgetReloadTask?.cancel()
        widgetReloadTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            WidgetCenter.shared.reloadAllTimelines()
        }
    }
}
