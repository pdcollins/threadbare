@testable import ArticleArchiver
import Foundation
import HNCore
import OfflineStorage
import Testing

@Test func backgroundPolicyCancelsBothTasksWhenCadenceIsOff() {
    var settings = DownloadSettings()
    settings.cadence = .off
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    let plan = BackgroundSchedulePolicy.makePlan(BackgroundSchedulePolicy.Request(
        now: now,
        settings: settings,
        lastSuccessDate: nil,
        pendingRefreshDate: now.addingTimeInterval(600),
        pendingProcessingDate: now.addingTimeInterval(600),
        pendingProcessingRequiresPower: false,
        forceRefresh: false,
        forceProcessing: false,
        reason: .ensureScheduled
    ))

    #expect(plan.refresh == .cancel)
    #expect(plan.processing == .cancel)
}

@Test func backgroundPolicyPreservesExistingPendingTasksOnBackgroundOrLaunch() {
    var settings = DownloadSettings()
    settings.cadence = .hourly
    settings.chargingOnly = false
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    let existingRefresh = now.addingTimeInterval(1_200)
    let existingProcessing = now.addingTimeInterval(300)
    let plan = BackgroundSchedulePolicy.makePlan(BackgroundSchedulePolicy.Request(
        now: now,
        settings: settings,
        lastSuccessDate: nil,
        pendingRefreshDate: existingRefresh,
        pendingProcessingDate: existingProcessing,
        pendingProcessingRequiresPower: false,
        forceRefresh: false,
        forceProcessing: false,
        reason: .ensureScheduled
    ))

    #expect(plan.refresh == .keepExisting)
    #expect(plan.processing == .keepExisting)
}

@Test func backgroundPolicyRefreshLaunchDoesNotStarvePendingProcessingTask() {
    var settings = DownloadSettings()
    settings.cadence = .hourly
    settings.chargingOnly = false
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    let existingProcessing = now.addingTimeInterval(-600)
    let plan = BackgroundSchedulePolicy.makePlan(BackgroundSchedulePolicy.Request(
        now: now,
        settings: settings,
        lastSuccessDate: now.addingTimeInterval(-3_600),
        pendingRefreshDate: nil,
        pendingProcessingDate: existingProcessing,
        pendingProcessingRequiresPower: false,
        forceRefresh: true,
        forceProcessing: false,
        reason: .afterTaskLaunch
    ))

    #expect(plan.refresh == .submit(earliestBeginDate: now.addingTimeInterval(3_600)))
    #expect(plan.processing == .keepExisting)
}

@Test func backgroundPolicyShorteningCadenceReplacesDistantPendingRequests() {
    var settings = DownloadSettings()
    settings.cadence = .hourly
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    let dailyPendingDate = now.addingTimeInterval(20 * 3_600)
    let plan = BackgroundSchedulePolicy.makePlan(BackgroundSchedulePolicy.Request(
        now: now,
        settings: settings,
        lastSuccessDate: nil,
        pendingRefreshDate: dailyPendingDate,
        pendingProcessingDate: dailyPendingDate,
        pendingProcessingRequiresPower: false,
        forceRefresh: false,
        forceProcessing: false,
        reason: .ensureScheduled
    ))

    let expectedInitial = now.addingTimeInterval(BackgroundSchedulePolicy.minimumInitialDelaySeconds)
    #expect(plan.refresh == .submit(earliestBeginDate: expectedInitial))
    #expect(plan.processing == .submit(earliestBeginDate: expectedInitial))
}

@Test func backgroundPolicyChargingOnlyChangeUpdatesOnlyProcessingTask() {
    var settings = DownloadSettings()
    settings.cadence = .hourly
    settings.chargingOnly = true
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let lastSuccess = now.addingTimeInterval(-20 * 60)

    let plan = BackgroundSchedulePolicy.makePlan(BackgroundSchedulePolicy.Request(
        now: now,
        settings: settings,
        lastSuccessDate: lastSuccess,
        pendingRefreshDate: now.addingTimeInterval(40 * 60),
        pendingProcessingDate: now.addingTimeInterval(40 * 60),
        pendingProcessingRequiresPower: false,
        forceRefresh: false,
        forceProcessing: true,
        reason: .cadenceChanged
    ))

    #expect(plan.refresh == .keepExisting)
    #expect(plan.processing == .submit(earliestBeginDate: now.addingTimeInterval(40 * 60)))
    #expect(plan.processingRequiresPower)
}

@Test func backgroundPolicyUsesMinimumDelayWhenNeverSyncedOrOverdueAndCadenceWhenRecent() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let oneHour: TimeInterval = 3_600
    let fifteenMinutes = BackgroundSchedulePolicy.minimumInitialDelaySeconds

    let neverSynced = BackgroundSchedulePolicy.nextEarliestBeginDate(
        now: now,
        interval: oneHour,
        lastSuccessDate: nil,
        reason: .ensureScheduled
    )
    #expect(neverSynced == now.addingTimeInterval(fifteenMinutes))

    let overdue = BackgroundSchedulePolicy.nextEarliestBeginDate(
        now: now,
        interval: oneHour,
        lastSuccessDate: now.addingTimeInterval(-7_200),
        reason: .ensureScheduled
    )
    #expect(overdue == now.addingTimeInterval(fifteenMinutes))

    let recent = BackgroundSchedulePolicy.nextEarliestBeginDate(
        now: now,
        interval: oneHour,
        lastSuccessDate: now.addingTimeInterval(-20 * 60),
        reason: .ensureScheduled
    )
    #expect(recent == now.addingTimeInterval(40 * 60))

    let afterLaunch = BackgroundSchedulePolicy.nextEarliestBeginDate(
        now: now,
        interval: oneHour,
        lastSuccessDate: nil,
        reason: .afterTaskLaunch
    )
    #expect(afterLaunch == now.addingTimeInterval(oneHour))
}

private final class MockBackgroundFeedURLProtocol: URLProtocol, @unchecked Sendable {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let body: Data
        let contentType: String
        if url.absoluteString.contains("topstories.json") {
            body = Data("[2001]".utf8)
            contentType = "application/json"
        } else if url.absoluteString.contains("item/2001.json") {
            let json = """
            {"id":2001,"title":"Fresh Top Story","url":"https://fresh.example/post","by":"alice","score":250,"descendants":0,"time":1700000000}
            """
            body = Data(json.utf8)
            contentType = "application/json"
        } else {
            let html = """
            <!doctype html><html><head><title>Fresh Top Story</title></head><body>
            <article><h1>Fresh Top Story</h1><p>This fresh post was downloaded during an automated background refresh.</p></article>
            </body></html>
            """
            body = Data(html.utf8)
            contentType = "text/html; charset=utf-8"
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": contentType]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Test func backgroundDownloadOnlyRefreshesFeedFirstAndStagesNewStory() async throws {
    let tempBase = FileManager.default.temporaryDirectory
        .appendingPathComponent("ThreadbareBGDownloadTest-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempBase) }

    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBackgroundFeedURLProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }

    let database = try DatabaseManager(databaseURL: tempBase.appendingPathComponent("test.sqlite"))
    let fileStore = try ArchiveFileStore(baseDirectory: tempBase)
    let repo = StoryRepository(database: database)
    let coordinator = OfflineSyncCoordinator(
        firebase: FirebaseHNClient(session: session),
        algolia: AlgoliaHNClient(session: session),
        archiver: ArticleArchiver(fileStore: fileStore, session: session),
        repository: repo,
        fileStore: fileStore,
        database: database
    )

    // Seed stale local stories that are NOT downloaded yet; background sync with refreshFeedsFirst
    // must still fetch the live top feed (story 2001) instead of silently archiving stale local rows.
    let staleStories = (1001...1015).map { id in
        Story(
            id: id,
            title: "Stale Story \(id)",
            url: URL(string: "https://stale.example/\(id)"),
            author: "old",
            score: 10,
            commentCount: 0,
            createdAt: .distantPast
        )
    }
    try await repo.upsertStories(staleStories, for: .top)

    var settings = DownloadSettings()
    settings.storiesPerSync = 10
    settings.feedsToSync = [.top]
    settings.includeComments = false
    settings.wifiOnly = false
    settings.respectLowDataMode = false
    settings.respectLowPowerMode = false

    let downloaded = try await coordinator.syncTopStories(
        settings: settings,
        downloadOnly: true,
        refreshFeedsFirst: true
    )

    #expect(downloaded == 1)
    let stagedIDs = await fileStore.listStagedStoryIDs()
    #expect(stagedIDs == [2001])
    let savedStory = try #require(try await repo.fetchStory(id: 2001))
    #expect(savedStory.offlineStatus == .stagedPendingProcessing)
    #expect(savedStory.offlineStatus.isAvailableOffline)
}

@Test func orderedFeedsToSyncAlwaysPrioritizesTopBeforeOtherFeeds() {
    let allSelected = Set(FeedType.allCases)
    #expect(OfflineSyncCoordinator.orderedFeedsToSync(from: allSelected) == FeedType.allCases)

    let subset: Set<FeedType> = [.show, .best, .top]
    #expect(OfflineSyncCoordinator.orderedFeedsToSync(from: subset) == [.top, .best, .show])

    #expect(OfflineSyncCoordinator.orderedFeedsToSync(from: []) == [.top])
}
