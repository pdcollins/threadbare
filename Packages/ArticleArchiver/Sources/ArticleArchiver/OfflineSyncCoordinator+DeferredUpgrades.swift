import Foundation
import HNCore
import OfflineStorage

struct DeferredUpgradeItem: Sendable {
    let story: Story?
    let storyID: Int
    let sourceURL: URL
    let currentWebPath: String?
    let hasReaderHTML: Bool
    let needsWebArchive: Bool
    let needsIntelligence: Bool
}

extension OfflineSyncCoordinator {
    /// Cancels any quietly running Phase 2b background upgrade pass (WebArchive / Apple Intelligence polish).
    public func cancelDeferredUpgrades() {
        deferredUpgradeTask?.cancel()
        deferredUpgradeTask = nil
    }

    func enqueueDeferredUpgrades(
        _ items: [DeferredUpgradeItem],
        settings: DownloadSettings,
        canContinueProcessing: (@Sendable () async -> Bool)?
    ) {
        let actionable = items.filter { $0.needsWebArchive || $0.needsIntelligence }
        guard !actionable.isEmpty else { return }

        let previousTask = deferredUpgradeTask
        let archiverRef = archiver
        let repositoryRef = repository
        let onUpgrade = onDeferredUpgradeComplete

        deferredUpgradeTask = Task.detached(priority: .utility) {
            await previousTask?.value
            guard !Task.isCancelled else { return }

            // 1. Pooled online `.webarchive` upgrades (2 concurrent offscreen WKWebViews).
            let webItems = actionable.filter(\.needsWebArchive)
            if !webItems.isEmpty {
                await Self.runPooledWebArchiveUpgrades(
                    webItems,
                    archiver: archiverRef,
                    repository: repositoryRef,
                    settings: settings,
                    canContinue: canContinueProcessing,
                    onUpgrade: onUpgrade
                )
            }

            // 2. Progressive on-device Apple Intelligence polish (sequential on ANE, combined prompt + image gate).
            let aiItems = actionable.filter(\.needsIntelligence)
            if !aiItems.isEmpty {
                await Self.runProgressiveIntelligencePolish(
                    aiItems,
                    archiver: archiverRef,
                    repository: repositoryRef,
                    settings: settings,
                    canContinue: canContinueProcessing,
                    onUpgrade: onUpgrade
                )
            }
        }
    }

    // swiftlint:disable:next function_parameter_count
    private nonisolated static func runPooledWebArchiveUpgrades(
        _ items: [DeferredUpgradeItem],
        archiver: ArticleArchiver,
        repository: StoryRepository,
        settings: DownloadSettings,
        canContinue: (@Sendable () async -> Bool)?,
        onUpgrade: (@Sendable () async -> Void)?
    ) async {
        await withTaskGroup(of: Bool.self) { group in
            var iterator = items.makeIterator()
            var upgradedAny = false

            for _ in 0..<WebArchiveCaptureHost.maxConcurrentCaptures {
                guard !Task.isCancelled, await Self.isAllowed(canContinue), let next = iterator.next() else { break }
                group.addTask {
                    await Self.upgradeSingleWebArchive(next, archiver: archiver, repository: repository, settings: settings)
                }
            }

            while let didUpgrade = await group.next() {
                if didUpgrade { upgradedAny = true }
                let allowed = await Self.isAllowed(canContinue)
                if Task.isCancelled || !allowed {
                    group.cancelAll()
                    break
                }
                if let next = iterator.next() {
                    group.addTask {
                        await Self.upgradeSingleWebArchive(next, archiver: archiver, repository: repository, settings: settings)
                    }
                }
            }
            if upgradedAny && !Task.isCancelled {
                await onUpgrade?()
            }
        }
    }

    private nonisolated static func upgradeSingleWebArchive(
        _ item: DeferredUpgradeItem,
        archiver: ArticleArchiver,
        repository: StoryRepository,
        settings: DownloadSettings
    ) async -> Bool {
        guard !Task.isCancelled,
              let upgrade = await archiver.upgradeArchiveWithWebArchive(
                  storyID: item.storyID,
                  sourceURL: item.sourceURL,
                  currentWebPath: item.currentWebPath,
                  hasReaderHTML: item.hasReaderHTML,
                  settings: settings
              ) else {
            return false
        }
        try? await repository.upgradeArchiveWebArchive(
            storyID: item.storyID,
            webArchivePath: upgrade.webArchivePath,
            byteSizeDelta: upgrade.byteSizeDelta,
            status: upgrade.status
        )
        return true
    }

    // swiftlint:disable:next function_parameter_count
    private nonisolated static func runProgressiveIntelligencePolish(
        _ items: [DeferredUpgradeItem],
        archiver: ArticleArchiver,
        repository: StoryRepository,
        settings: DownloadSettings,
        canContinue: (@Sendable () async -> Bool)?,
        onUpgrade: (@Sendable () async -> Void)?
    ) async {
        var polishedAny = false
        for item in items {
            guard !Task.isCancelled, await Self.isAllowed(canContinue) else { break }
            guard let existing = try? await repository.fetchArchive(storyID: item.storyID),
                  existing.readerHTMLPath != nil,
                  let polished = try? await archiver.enhanceCachedArchiveOffline(
                      existing,
                      filterImages: settings.enableIntelligenceImageFiltering
                  ), !Task.isCancelled else {
                continue
            }
            let status: OfflineStatus = polished.webArchivePath != nil ? .webArchiveCached : .readerCached
            try? await repository.saveArchive(polished, status: status)
            polishedAny = true
        }
        if polishedAny && !Task.isCancelled {
            await onUpgrade?()
        }
    }

    private nonisolated static func isAllowed(_ check: (@Sendable () async -> Bool)?) async -> Bool {
        if Task.isCancelled { return false }
        if let check { return await check() }
        return true
    }
}
