#if DEBUG
import ArticleArchiver
import Foundation
import HNCore
import OfflineStorage

extension AppContainer {
    static func prepareQABeforeSettingsLoad(
        _ config: QALaunchConfiguration,
        database: DatabaseManager,
        fileStore: ArchiveFileStore
    ) {
        if config.resetState {
            QAFixtureSeeder.resetState(database: database, fileStore: fileStore)
        }
    }

    func applyQAConfigurationIfNeeded(
        _ config: QALaunchConfiguration,
        database: DatabaseManager,
        fileStore: ArchiveFileStore
    ) {
        if config.forceOffline {
            isOnline = false
        }
        if config.seedFixtures {
            let seeded = QAFixtureSeeder.seedFixtures(
                database: database,
                fileStore: fileStore,
                seedShareQueue: config.seedShareQueue
            )
            cachedFeedStories = seeded
            loadedFeedsInSession = Set(FeedType.allCases)
        }
        if config.showFlightPackBanner {
            activeSyncProgress = SyncProgress(
                phase: .downloading,
                completed: 3,
                total: 10,
                currentTitle: "Designing Offline-First SQLite Architecture on iOS"
            )
            stageAnimator.reportStage(.downloading(progress: 0.45), for: QAFixtureIDs.uncachedOnline)
        }
    }
}
#endif
