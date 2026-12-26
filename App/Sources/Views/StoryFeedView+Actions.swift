import ArticleArchiver
import HNCore
import SwiftUI

extension StoryFeedView {
    func performBatchMarkRead(_ isRead: Bool) async {
        let ids = Array(multiSelect.selectedIDs)
        guard !ids.isEmpty else { return }
        try? await container.repository.markStoriesRead(ids: ids, isRead: isRead)
        if !isRead {
            for id in ids { ReaderWebViewPool.shared.invalidate(for: id) }
        }
        container.recordReadChange(storyIDs: ids, isRead: isRead)
        multiSelect.finish()
        container.notifyLibraryChanged()
        container.scheduleAutoCloudSync()
    }

    func performBatchDownload() {
        let ids = multiSelect.selectedIDs
        let targets = displayedStories.filter {
            ids.contains($0.id) && (!$0.offlineStatus.isAvailableOffline || $0.offlineStatus == .failed)
        }
        multiSelect.finish()
        for story in targets {
            container.ensureStoryDownloadStarted(story, force: story.offlineStatus == .failed)
        }
    }

    func performBatchDeleteLocal() async {
        let ids = Array(multiSelect.selectedIDs)
        guard !ids.isEmpty else { return }
        let removed = (try? await container.repository.deleteLocalArchives(forStoryIDs: ids, fileStore: container.fileStore)) ?? 0
        for id in ids {
            ReaderWebViewPool.shared.invalidate(for: id, includeLiveWeb: true)
        }
        multiSelect.finish()
        if removed > 0 {
            container.notifyLibraryChanged()
            container.scheduleWidgetReload()
        }
    }

    func scrollToTop(using scrollProxy: ScrollViewProxy) {
        guard let topID = displayedStories.first?.id else { return }
        if reduceMotion { scrollProxy.scrollTo(topID, anchor: .top) } else {
            withAnimation(.easeInOut(duration: 0.35)) { scrollProxy.scrollTo(topID, anchor: .top) }
        }
    }

    func muteDomain(_ domain: String) {
        let clean = domain.lowercased()
        if !container.downloadSettings.mutedDomains.contains(clean) {
            container.downloadSettings.mutedDomains.append(clean)
            container.recordDomainMuteChange(domain: clean, isMuted: true)
            container.notifyLibraryChanged()
            container.scheduleAutoCloudSync()
        }
    }

    func performSearch(query: String) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { Task { await reloadLocal(preserveOrder: false, animated: true) }; return }

        let currentFilter = filterMode
        searchTask = Task {
            let cutoff = currentFilter == .all ? container.downloadSettings.searchLookbackWindow.cutoffDate() : nil
            let offlineMatches = (try? await container.repository.searchOfflineStories(
                query: trimmed,
                since: cutoff,
                onlyOfflineReady: currentFilter == .offlineOnly,
                onlyBookmarked: currentFilter == .bookmarked
            )) ?? []
            guard !Task.isCancelled else { return }
            stories = offlineMatches
            await loadReadingMinutes(for: offlineMatches)
            guard currentFilter == .all else { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            if let onlineMatches = try? await container.algolia.searchStories(query: trimmed, since: cutoff) {
                guard !Task.isCancelled else { return }
                let existingIDs = Set(offlineMatches.map(\.id))
                let rawMerged = offlineMatches + onlineMatches.filter { !existingIDs.contains($0.id) }
                let persisted = (try? await container.repository.fetchStories(byIDs: rawMerged.map(\.id))) ?? [:]
                let merged = rawMerged.map { persisted[$0.id] ?? $0 }
                stories = merged
                await loadReadingMinutes(for: merged)
            }
        }
    }

    func refreshDisplayedStoryStatesFromDisk() async {
        guard !stories.isEmpty else { return }
        let persisted = (try? await container.repository.fetchStories(byIDs: stories.map(\.id))) ?? [:]
        stories = stories.map { persisted[$0.id] ?? $0 }
        await loadReadingMinutes(for: stories)
    }

    func toggleBookmark(_ story: Story) async {
        if let updated = try? await container.repository.toggleBookmark(storyID: story.id) {
            container.recordBookmarkChange(storyIDs: [story.id], isBookmarked: updated)
        }
        container.scheduleAutoCloudSync()
        await reloadLocal(preserveOrder: filterMode == .all, animated: filterMode != .all)
    }

    func toggleReadState(_ story: Story) async {
        let next = !story.isRead
        try? await container.repository.markRead(storyID: story.id, isRead: next)
        if !next {
            ReaderWebViewPool.shared.invalidate(for: story.id)
        }
        container.recordReadChange(storyIDs: [story.id], isRead: next)
        container.scheduleAutoCloudSync()
        await reloadLocal(preserveOrder: filterMode == .all, animated: false)
    }

    func loadNextPageIfNeeded(currentStory: Story) {
        guard !container.isQAFixtureMode, filterMode == .all, searchText.trimmingCharacters(in: .whitespaces).isEmpty,
              container.isOnline, hasMorePages, !isLoadingMore, !isRefreshing else { return }
        let list = displayedStories
        guard let idx = list.firstIndex(where: { $0.id == currentStory.id }), idx >= max(0, list.count - 5) else { return }
        Task { await loadNextPage() }
    }

    func loadNextPage() async {
        guard !container.isQAFixtureMode, filterMode == .all, searchText.trimmingCharacters(in: .whitespaces).isEmpty,
              container.isOnline, hasMorePages, !isLoadingMore, !isRefreshing else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let targetFeed = selectedFeed
        if let updated = try? await container.syncCoordinator.fetchNextFeedPage(targetFeed, loadedCount: displayedStories.count, pageSize: 30),
           !updated.isEmpty, selectedFeed == targetFeed {
            let mutedSet = Set(container.downloadSettings.mutedDomains.map { $0.lowercased() })
            let filtered = mutedSet.isEmpty ? updated : updated.filter { story in
                guard let domain = story.domain?.lowercased() else { return true }
                return !mutedSet.contains(domain)
            }
            stories = filtered
            container.cachedFeedStories[targetFeed] = filtered
            await loadReadingMinutes(for: filtered)
        }
        hasMorePages = await container.syncCoordinator.hasMoreFeedPages(for: targetFeed, loadedCount: stories.count)
    }

    func reloadLocal(preserveOrder: Bool = false, animated: Bool = false) async {
        let limit = max(60, stories.count)
        let fetched = (try? await container.repository.fetchStories(
            feed: filterMode == .bookmarked ? nil : selectedFeed,
            onlyOfflineReady: filterMode == .offlineOnly,
            onlyBookmarked: filterMode == .bookmarked,
            hideRead: container.downloadSettings.hideReadStories && filterMode != .bookmarked,
            mutedDomains: container.downloadSettings.mutedDomains,
            limit: limit
        )) ?? []

        let resolved: [Story]
        if preserveOrder, !stories.isEmpty {
            let byID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) })
            let updatedExisting = stories.compactMap { byID[$0.id] }
            let existingIDs = Set(updatedExisting.map(\.id))
            let newTrailing = fetched.filter { !existingIDs.contains($0.id) }
            resolved = updatedExisting + newTrailing
        } else {
            resolved = fetched
        }

        if animated && !reduceMotion {
            withAnimation(.easeInOut(duration: 0.22)) {
                stories = resolved
            }
        } else {
            stories = resolved
        }
        if filterMode == .all {
            container.cachedFeedStories[selectedFeed] = resolved
        }
        await loadReadingMinutes(for: resolved)
    }

    func loadReadingMinutes(for list: [Story]) async {
        let ids = list.map(\.id)
        readingMinutesByStoryID = (try? await container.repository.fetchEstimatedReadingMinutes(storyIDs: ids)) ?? [:]
    }

    func refreshFromNetwork(animated: Bool = true) async {
        guard container.isOnline else {
            didAttemptOfflineRefresh = true
            return
        }
        didAttemptOfflineRefresh = false
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let targetFeed = selectedFeed
        _ = try? await container.syncCoordinator.refreshFeed(targetFeed, limit: 30)
        hasMorePages = await container.syncCoordinator.hasMoreFeedPages(for: targetFeed, loadedCount: 30)
        await reloadLocal(preserveOrder: false, animated: animated)
    }
}
