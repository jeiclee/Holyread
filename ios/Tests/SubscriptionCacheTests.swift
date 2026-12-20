import Foundation
import os
import XCTest
@testable import Holyread

@MainActor
final class SubscriptionCacheTests: XCTestCase {
    func testConfirmedUnsubscribePersistsAndKeepsSavedArticleOffline() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        let subscriptions = SubscriptionsModel(repository: repository)
        await subscriptions.load()
        let all = ArticleListModel(stream: .all, feed: nil, repository: repository)
        await all.load()
        XCTAssertEqual(all.articles.map(\.id), [21, 12, 11])
        XCTAssertFalse(all.isShowingCachedArticles)
        _ = try await repository.detail(id: 11)

        await subscriptions.unsubscribe(feedID: 1)
        XCTAssertEqual(subscriptions.subscriptions.map(\.id), [2])
        XCTAssertNil(subscriptions.unsubscribeFailure)
        _ = try await repository.refresh(feedID: 1)
        let cachedSubscriptions = await repository.cachedSubscriptions()
        XCTAssertEqual(cachedSubscriptions.map(\.id), [2])

        await fixture.server.goOffline()
        await all.load()
        XCTAssertEqual(all.articles.map(\.id), [21])
        XCTAssertTrue(all.isShowingCachedArticles)
        XCTAssertNotNil(all.error)

        let restarted = fixture.repository()
        let unread = ArticleListModel(stream: .unread, feed: nil, repository: restarted)
        await unread.load()
        XCTAssertEqual(unread.articles.map(\.id), [21])
        XCTAssertTrue(unread.isShowingCachedArticles)
        let saved = ArticleListModel(stream: .saved, feed: nil, repository: restarted)
        await saved.load()
        let article = try XCTUnwrap(saved.articles.first)
        XCTAssertEqual(article.id, 11)
        XCTAssertTrue(article.isSaved)
        XCTAssertFalse(article.isRead)
        let reader = ArticleReaderModel(article: article, repository: restarted)
        await reader.load()
        XCTAssertEqual(reader.detail?.body, "Original article body")
        XCTAssertEqual(reader.detail?.translation?.content, "原有译文")
    }

    func testHTTPFailureAndOfflineUnsubscribeKeepLastConfirmedMembership() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        let subscriptions = SubscriptionsModel(repository: repository)
        await subscriptions.load()
        await fixture.server.rejectDeletion()
        await subscriptions.unsubscribe(feedID: 1)
        XCTAssertEqual(subscriptions.subscriptions.map(\.id), [1, 2])
        XCTAssertTrue(try XCTUnwrap(subscriptions.unsubscribeFailure).message.contains("稍后重试"))

        await fixture.server.goOffline()
        await subscriptions.unsubscribe(feedID: 1)
        XCTAssertEqual(subscriptions.subscriptions.map(\.id), [1, 2])
        XCTAssertTrue(try XCTUnwrap(subscriptions.unsubscribeFailure).message.contains("无法连接"))
        let cached = await fixture.repository().cachedSubscriptions()
        XCTAssertEqual(cached.map(\.id), [1, 2])
    }

    func testOfflineReturnToSubscriptionsShowsChangesConfirmedOnAnotherTab() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        let profile = SubscriptionsModel(repository: repository)
        await profile.load()
        XCTAssertEqual(profile.subscriptions.map(\.id), [1, 2])

        try await repository.unsubscribe(feedID: 1)
        _ = try await repository.subscribe(feedID: 105)
        await fixture.server.goOffline()
        await profile.load()

        XCTAssertEqual(Set(profile.subscriptions.map(\.id)), [2, 105])
        XCTAssertNotNil(profile.error)
    }

    func testOlderSubscriptionResponseCannotRestoreCancelledFeed() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        _ = try await repository.subscriptions()
        let gate = ResponseGate()
        await fixture.server.holdNextFeedList(with: gate)
        let old = Task { try await repository.subscriptions() }
        await gate.waitForRequest()
        do {
            try await repository.unsubscribe(feedID: 1)
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()

        let returned = try await old.value
        XCTAssertEqual(returned.map(\.id), [2])
        let latest = try await repository.articles(in: .all)
        XCTAssertEqual(latest.items.map(\.id), [21])
    }

    func testOlderSubscriptionResponseCannotOverwriteNewerQuery() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        _ = try await repository.subscriptions()
        let gate = ResponseGate()
        await fixture.server.holdNextFeedList(with: gate)
        let old = Task { try await repository.subscriptions() }
        await gate.waitForRequest()
        await fixture.server.removeSubscription(1)

        let latest: [Subscription]
        do {
            latest = try await repository.subscriptions()
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()

        let returned = try await old.value
        XCTAssertEqual(latest.map(\.id), [2])
        XCTAssertEqual(returned.map(\.id), [2])
        let restored = await fixture.repository().cachedSubscriptions()
        XCTAssertEqual(restored.map(\.id), [2])
    }

    func testFailedNewerQueryDoesNotDiscardPendingSubscriptionResponse() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        _ = try await repository.subscriptions()
        await fixture.server.removeSubscription(1)
        let gate = ResponseGate()
        await fixture.server.holdNextFeedList(with: gate)
        let old = Task { try await repository.subscriptions() }
        await gate.waitForRequest()
        await fixture.server.goOffline()

        do {
            _ = try await repository.subscriptions()
            XCTFail("Expected the later request to fail while offline.")
        } catch ReaderError.offline {
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()

        let returned = try await old.value
        XCTAssertEqual(returned.map(\.id), [2])
        let restored = await fixture.repository().cachedSubscriptions()
        XCTAssertEqual(restored.map(\.id), [2])
    }
}

@MainActor
final class ArticleListModelTests: XCTestCase {
    func testConfirmedFavoriteRemovalUpdatesListAndPreventsRepeatRequest() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        let saved = ArticleListModel(stream: .saved, feed: nil, repository: repository)
        await saved.load()
        let article = try XCTUnwrap(saved.articles.first)
        let gate = ResponseGate()
        await fixture.server.holdNextFavoriteChange(with: gate)

        let change = Task { try await saved.toggleFavorite(for: article) }
        await gate.waitForRequest()
        XCTAssertTrue(saved.articles.first?.isSaved == true)
        XCTAssertEqual(saved.updatingFavoriteIDs, [article.id])
        try await saved.toggleFavorite(for: article)
        await gate.release()
        try await change.value

        XCTAssertTrue(saved.articles.isEmpty)
        XCTAssertTrue(saved.updatingFavoriteIDs.isEmpty)
        let writes = await fixture.server.favoriteChanges
        XCTAssertEqual(writes, [false])
        let detail = try await repository.detail(id: article.id)
        XCTAssertFalse(detail.article.isSaved)
        XCTAssertEqual(detail.translation?.content, "原有译文")
    }

    func testFailedFavoriteRemainsVisibleAndCanBeRetried() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        let all = ArticleListModel(stream: .all, feed: nil, repository: repository)
        await all.load()
        let article = try XCTUnwrap(all.articles.first { $0.id == 11 })
        await fixture.server.rejectFavoriteChange(true)

        do {
            try await all.toggleFavorite(for: article)
            XCTFail("Expected the favorite change to fail.")
        } catch ReaderError.service {
            XCTAssertTrue(all.articles.first { $0.id == article.id }?.isSaved == true)
            XCTAssertTrue(all.updatingFavoriteIDs.isEmpty)
        }

        await fixture.server.rejectFavoriteChange(false)
        try await all.toggleFavorite(for: article)
        let unsaved = try XCTUnwrap(all.articles.first { $0.id == article.id })
        XCTAssertFalse(unsaved.isSaved)
        try await all.toggleFavorite(for: unsaved)
        XCTAssertTrue(all.articles.first { $0.id == article.id }?.isSaved == true)
        let saved = ArticleListModel(stream: .saved, feed: nil, repository: repository)
        await saved.load()
        XCTAssertEqual(saved.articles.map(\.id), [article.id])
    }

    func testDetailUpdatesUnreadListMembershipInBothDirections() async throws {
        let fixture = try makeFixture(for: self)
        let unread = ArticleListModel(stream: .unread, feed: nil, repository: fixture.repository())
        await unread.load()
        XCTAssertEqual(unread.articles.map(\.id), [21, 11])
        var article = try XCTUnwrap(unread.articles.first)
        article.isRead = true
        unread.apply(article)
        XCTAssertEqual(unread.articles.map(\.id), [11])
        article.isRead = false
        unread.apply(article)
        XCTAssertEqual(unread.articles.map(\.id), [21, 11])
    }

    func testSingleFeedRefreshKeepsThePageOnFailureAndRetriesTheFetch() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        let subscriptions = try await repository.subscriptions()
        let feed = try XCTUnwrap(subscriptions.first { $0.id == 1 })
        let list = ArticleListModel(stream: .feed(1), feed: feed, repository: repository)
        await fixture.server.enableArticlePaging()
        await list.load()
        XCTAssertEqual(list.articles.map(\.id), [12, 11])
        XCTAssertEqual(list.cursor, "next-page")
        let initialRequests = await fixture.server.singleFeedRefreshRequests
        XCTAssertEqual(initialRequests, 0)

        let gate = ResponseGate()
        defer { Task { await gate.release() } }
        await fixture.server.rejectSingleFeedRefresh(true)
        await fixture.server.holdNextRefresh(with: gate)
        let refresh = Task { await list.refreshFeed() }
        await gate.waitForRequest()
        XCTAssertTrue(list.refreshingFeed)
        await list.refreshFeed()
        let pendingRequests = await fixture.server.singleFeedRefreshRequests
        XCTAssertEqual(pendingRequests, 1)
        await gate.release()
        await refresh.value

        XCTAssertEqual(list.articles.map(\.id), [12, 11])
        XCTAssertEqual(list.cursor, "next-page")
        XCTAssertTrue(list.feedRefreshError?.contains("未能刷新订阅源") == true)
        XCTAssertNil(list.error)

        await fixture.server.rejectSingleFeedRefresh(false)
        await list.refreshFeed()
        let totalRequests = await fixture.server.singleFeedRefreshRequests
        XCTAssertEqual(totalRequests, 2)
        XCTAssertEqual(list.articles.map(\.id), [14, 12, 11])
        XCTAssertNil(list.feedRefreshError)
        XCTAssertFalse(list.refreshingFeed)
    }

    func testReturningToHomeWhilePagingUsesConfirmedSubscriptionsEvenOffline() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        let home = ArticleListModel(stream: .all, feed: nil, repository: repository)
        await fixture.server.enableArticlePaging()
        await home.load()
        XCTAssertEqual(home.articles.map(\.id), [21, 12, 11])
        XCTAssertNotNil(home.cursor)

        let gate = ResponseGate()
        await fixture.server.holdNextArticlePage(with: gate)
        defer { Task { await gate.release() } }
        let olderPage = Task { await home.loadMore() }
        await gate.waitForRequest()
        try await repository.unsubscribe(feedID: 1)
        await fixture.server.goOffline()
        await home.load()

        XCTAssertEqual(home.articles.map(\.id), [21])
        XCTAssertTrue(home.isShowingCachedArticles)
        XCTAssertNotNil(home.error)
        XCTAssertNil(home.cursor)

        await gate.release()
        await olderPage.value
        XCTAssertEqual(home.articles.map(\.id), [21])
        XCTAssertNil(home.pagingError)
        XCTAssertFalse(home.loadingMore)
    }
}

final class DeploymentURLTests: XCTestCase {
    func testAcceptsHTTPSDeploymentAtAPrefix() {
        let value = "https://reader.example.test/staging"
        XCTAssertEqual(ReaderAPI.deploymentURL(value)?.absoluteString, value)
    }

    func testIgnoresMissingOrUnsafeDeploymentSettings() {
        XCTAssertNil(ReaderAPI.deploymentURL(nil))
        for value in ["", "$(HOLYREAD_API_BASE_URL)", "https://", "http://reader.example.test",
                      "https://name:pass@reader.example.test", "https://reader.example.test/?q=x",
                      "https://reader.example.test/#reader"] {
            XCTAssertNil(ReaderAPI.deploymentURL(value), value)
        }
    }

    func testSimulatorCanUseExplicitLoopbackBuildURL() {
        let loopback = "http://127.0.0.1:8000"
        XCTAssertEqual(ReaderAPI.deploymentURL(loopback, allowLoopbackHTTP: true)?.absoluteString, loopback)
        XCTAssertNil(ReaderAPI.deploymentURL(loopback))
        XCTAssertNil(ReaderAPI.deploymentURL("http://reader.example.test:8000", allowLoopbackHTTP: true))
    }
}

@MainActor
final class CatalogRepositoryTests: XCTestCase {
    func testLoadsTenCatalogSourcesWithMetadataAndSubscriptionStatus() async throws {
        let fixture = try makeFixture(for: self, catalogSubscriptions: [102])
        let repository = fixture.repository()
        let feeds = try await repository.catalogFeeds()
        XCTAssertEqual(feeds.count, 10)
        XCTAssertEqual(Set(feeds.map(\.id)).count, 10)

        let nasa = try XCTUnwrap(feeds.first { $0.name == "NASA" })
        XCTAssertEqual(nasa.id, 105)
        XCTAssertEqual(nasa.description, "美国国家航空航天局发布的航天任务、太空探索和科学研究动态。")
        XCTAssertEqual(nasa.category, "Science")
        XCTAssertEqual(nasa.keywords, ["太空探索", "Space exploration"])
        XCTAssertEqual(nasa.country, "US")
        XCTAssertEqual(nasa.language, "en")
        XCTAssertNil(nasa.iconURL)
        XCTAssertEqual(nasa.feedURL.absoluteString, "https://www.nasa.gov/news-release/feed/")
        XCTAssertFalse(nasa.isSubscribed)

        let ars = try XCTUnwrap(feeds.first { $0.name == "Ars Technica" })
        XCTAssertEqual(ars.iconURL?.absoluteString, "https://example.test/ars.png")
        XCTAssertTrue(ars.isSubscribed)
        let cachedSubscriptions = await repository.cachedSubscriptions()
        XCTAssertTrue(cachedSubscriptions.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cacheURL.path))
    }

    func testSearchesByNASAAndChineseKeywords() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        let nasa = try await repository.catalogFeeds(query: "NASA")
        XCTAssertEqual(nasa.map(\.name), ["NASA"])
        let ai = try await repository.catalogFeeds(query: " 人工智能 ")
        XCTAssertEqual(ai.map(\.name), ["MIT Technology Review", "TechCrunch", "The Verge"])
        let sent = await fixture.server.lastCatalogQuery
        XCTAssertEqual(sent["q"], "人工智能")
    }

    func testFiltersCatalogByCategory() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        for (category, count) in [("World", 3), ("Technology", 4), ("Science", 3)] {
            let feeds = try await repository.catalogFeeds(category: category)
            XCTAssertEqual(feeds.count, count)
            XCTAssertTrue(feeds.allSatisfy { $0.category == category })
        }
    }

    func testSendsLimitAndOffsetWithSearchAndCategory() async throws {
        let fixture = try makeFixture(for: self)
        let page = try await fixture.repository().catalogFeeds(
            query: "人工智能", category: "Technology", limit: 1, offset: 1
        )
        let sent = await fixture.server.lastCatalogQuery
        XCTAssertEqual(sent, ["q": "人工智能", "category": "Technology", "limit": "1", "offset": "1"])
        XCTAssertEqual(page.map(\.name), ["TechCrunch"])
    }

    func testOmitsBlankFiltersAndAcceptsEmptyResults() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        let all = try await repository.catalogFeeds(query: " \n ", category: "")
        let sent = await fixture.server.lastCatalogQuery
        XCTAssertEqual(sent, ["limit": "30", "offset": "0"])
        XCTAssertEqual(all.count, 10)
        let empty = try await repository.catalogFeeds(query: "no matching source")
        XCTAssertTrue(empty.isEmpty)
    }

    func testCatalogServiceAndNetworkFailuresLeaveReaderDataIntact() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        _ = try await repository.articles(in: .all)
        let before = try Data(contentsOf: fixture.cacheURL)

        await fixture.server.failCatalog(with: .service)
        do {
            _ = try await repository.catalogFeeds()
            XCTFail("Expected a catalog service error.")
        } catch ReaderError.service(let message) {
            XCTAssertEqual(message, "目录暂不可用，请稍后重试。")
        }

        await fixture.server.failCatalog(with: .offline)
        do {
            _ = try await repository.catalogFeeds()
            XCTFail("Expected a catalog network error.")
        } catch ReaderError.offline {}

        XCTAssertEqual(try Data(contentsOf: fixture.cacheURL), before)
        let cachedSubscriptions = await repository.cachedSubscriptions()
        let cachedArticles = await repository.cachedArticles(in: .all)
        XCTAssertEqual(cachedSubscriptions.map(\.id), [1, 2])
        XCTAssertEqual(cachedArticles.map(\.id), [21, 12, 11])
        let subscriptions = try await repository.subscriptions()
        let articles = try await repository.articles(in: .all)
        XCTAssertEqual(subscriptions.map(\.id), [1, 2])
        XCTAssertEqual(articles.items.map(\.id), [21, 12, 11])
    }

    func testOlderSubscriptionListCannotHideNewCatalogSubscription() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        _ = try await repository.subscriptions()
        let gate = ResponseGate()
        await fixture.server.holdNextFeedList(with: gate)
        let old = Task { try await repository.subscriptions() }
        await gate.waitForRequest()
        do {
            _ = try await repository.subscribe(feedID: 105)
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()

        let returned = try await old.value
        let cached = await fixture.repository().cachedSubscriptions()
        XCTAssertEqual(Set(returned.map(\.id)), [1, 2, 105])
        XCTAssertEqual(Set(cached.map(\.id)), [1, 2, 105])
    }

    func testOlderCatalogQueryCannotRestoreSubscriptionCancelledElsewhere() async throws {
        let fixture = try makeFixture(for: self, catalogSubscriptions: [105])
        let repository = fixture.repository()
        let gate = ResponseGate()
        await fixture.server.holdNextCatalog(with: gate)
        let old = Task { try await repository.catalogFeeds(query: "NASA") }
        await gate.waitForRequest()
        do {
            try await repository.unsubscribe(feedID: 105)
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()

        let returned = try await old.value
        XCTAssertEqual(returned.map(\.isSubscribed), [false])
    }
}

@MainActor
final class DiscoverModelTests: XCTestCase {
    func testAdditionWaitsForConfirmationAndPreventsDuplicateRequests() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        _ = try await repository.subscriptions()
        let model = DiscoverModel(repository: repository)
        model.query = "NASA"
        await model.load()
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [false])

        let gate = ResponseGate()
        await fixture.server.holdNextAddition(with: gate)
        let pending = Task { await model.setSubscribed(true, feedID: 105) }
        await gate.waitForRequest()
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [false])
        XCTAssertTrue(model.updatingSubscriptionIDs.contains(105))
        await model.setSubscribed(true, feedID: 105)
        let additionsWhilePending = await fixture.server.additions
        XCTAssertEqual(additionsWhilePending, [105])

        await gate.release()
        await pending.value
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [true])
        XCTAssertFalse(model.updatingSubscriptionIDs.contains(105))
        await model.setSubscribed(true, feedID: 105)
        let allAdditions = await fixture.server.additions
        let subscriptions = await fixture.repository().cachedSubscriptions()
        XCTAssertEqual(allAdditions, [105])
        XCTAssertEqual(Set(subscriptions.map(\.id)), [1, 2, 105])
    }

    func testFailedAdditionPreservesStateAndCanBeRetried() async throws {
        let fixture = try makeFixture(for: self)
        let model = DiscoverModel(repository: fixture.repository())
        model.query = "NASA"
        await model.load()

        await fixture.server.rejectAddition()
        await model.setSubscribed(true, feedID: 105)
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [false])
        XCTAssertFalse(model.updatingSubscriptionIDs.contains(105))
        XCTAssertTrue(model.subscriptionError(for: try XCTUnwrap(model.feeds.first))?.contains("添加订阅") == true)

        await fixture.server.rejectAddition(false)
        await model.setSubscribed(true, feedID: 105)
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [true])
        XCTAssertNil(model.subscriptionError(for: try XCTUnwrap(model.feeds.first)))
    }

    func testFailedCancellationPreservesStateAndCanBeRetried() async throws {
        let fixture = try makeFixture(for: self, catalogSubscriptions: [105])
        let repository = fixture.repository()
        _ = try await repository.subscriptions()
        let model = DiscoverModel(repository: repository)
        model.query = "NASA"
        await model.load()
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [true])

        await fixture.server.rejectDeletion()
        await model.setSubscribed(false, feedID: 105)
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [true])
        XCTAssertTrue(model.subscriptionError(for: try XCTUnwrap(model.feeds.first))?.contains("取消订阅") == true)
        let afterFailure = await repository.cachedSubscriptions()
        XCTAssertEqual(Set(afterFailure.map(\.id)), [1, 2, 105])

        await fixture.server.rejectDeletion(false)
        await model.setSubscribed(false, feedID: 105)
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [false])
        XCTAssertNil(model.subscriptionError(for: try XCTUnwrap(model.feeds.first)))
        let restored = await fixture.repository().cachedSubscriptions()
        XCTAssertEqual(restored.map(\.id), [1, 2])
    }

    func testMembershipFollowsSearchCategoryPagingAndFreshServerReads() async throws {
        let fixture = try makeFixture(for: self)
        let model = DiscoverModel(repository: fixture.repository(), pageSize: 2)
        model.query = "NASA"
        await model.load()
        await model.setSubscribed(true, feedID: 105)

        model.category = .science
        await model.load()
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [true])
        model.category = .world
        await model.load()
        XCTAssertTrue(model.feeds.isEmpty)
        model.query = ""
        model.category = .science
        await model.load()
        await model.loadMore()
        XCTAssertEqual(model.feeds.map(\.name), ["NASA", "Nature", "ScienceDaily"])
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [true, false, false])

        await fixture.server.removeSubscription(105)
        await model.load()
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [false, false])
    }

    func testReturningToCatalogShowsTheConfirmedUnsubscribeEvenOffline() async throws {
        let fixture = try makeFixture(for: self, catalogSubscriptions: [105])
        let repository = fixture.repository()
        let model = DiscoverModel(repository: repository)
        model.query = "NASA"
        model.category = .science
        await model.load()
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [true])

        try await repository.unsubscribe(feedID: 105)
        await fixture.server.failCatalog(with: .offline)
        await model.load()
        XCTAssertEqual(model.query, "NASA")
        XCTAssertEqual(model.category, .science)
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [false])
        XCTAssertNotNil(model.error)

        await fixture.server.failCatalog(with: nil)
        await model.load()
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [false])
        XCTAssertNil(model.error)
    }

    func testLateCatalogResponseCannotUndoConfirmedAddition() async throws {
        let fixture = try makeFixture(for: self)
        let model = DiscoverModel(repository: fixture.repository())
        model.query = "NASA"
        await model.load()
        let gate = ResponseGate()
        await fixture.server.holdNextCatalog(with: gate)
        let old = Task { await model.load() }
        await gate.waitForRequest()

        await model.setSubscribed(true, feedID: 105)
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [true])
        await gate.release()
        await old.value
        XCTAssertEqual(model.feeds.map(\.isSubscribed), [true])
        XCTAssertFalse(model.isLoading)
    }

    func testPagingRefreshAndCombinedFilters() async throws {
        let fixture = try makeFixture(for: self)
        let model = DiscoverModel(repository: fixture.repository(), pageSize: 4)
        await model.load()
        XCTAssertEqual(model.feeds.count, 4)
        XCTAssertTrue(model.hasMore)

        await model.loadMore()
        XCTAssertEqual(Set(model.feeds.map(\.id)).count, 8)
        let secondQuery = await fixture.server.lastCatalogQuery
        XCTAssertEqual(secondQuery["offset"], "4")
        await model.loadMore()
        XCTAssertEqual(model.feeds.count, 10)
        XCTAssertFalse(model.hasMore)

        await model.load()
        XCTAssertEqual(model.feeds.count, 4)
        let refreshedQuery = await fixture.server.lastCatalogQuery
        XCTAssertEqual(refreshedQuery["offset"], "0")

        model.query = "人工智能"
        model.category = .technology
        await model.load()
        XCTAssertEqual(model.feeds.map(\.name), ["MIT Technology Review", "TechCrunch", "The Verge"])
        model.category = .science
        await model.load()
        XCTAssertEqual(model.query, "人工智能")
        XCTAssertTrue(model.feeds.isEmpty)
        XCTAssertNil(model.error)
        XCTAssertFalse(model.isLoading)
    }

    func testInitialErrorAndPagingRetryPreserveResults() async throws {
        let fixture = try makeFixture(for: self)
        let model = DiscoverModel(repository: fixture.repository(), pageSize: 4)
        await fixture.server.failCatalog(with: .service)
        await model.load()
        XCTAssertEqual(model.error, "目录暂不可用，请稍后重试。")
        XCTAssertFalse(model.isLoading)

        await fixture.server.failCatalog(with: nil)
        await model.load()
        let firstPage = model.feeds.map(\.id)
        XCTAssertEqual(firstPage.count, 4)
        XCTAssertNil(model.error)
        await fixture.server.failCatalog(with: .offline)
        await model.loadMore()
        XCTAssertEqual(model.feeds.map(\.id), firstPage)
        XCTAssertNotNil(model.pagingError)
        XCTAssertTrue(model.hasMore)
        await fixture.server.failCatalog(with: nil)
        await model.loadMore()
        XCTAssertEqual(model.feeds.count, 8)
        XCTAssertNil(model.pagingError)
    }

    func testLateSearchCannotReplaceCurrentQuery() async throws {
        let fixture = try makeFixture(for: self)
        let model = DiscoverModel(repository: fixture.repository())
        let gate = ResponseGate()
        await fixture.server.holdNextCatalog(with: gate)
        model.query = "NASA"
        let first = Task { await model.load(debounceSearch: true) }
        await gate.waitForRequest()
        XCTAssertTrue(model.isLoading)

        model.query = "人工智能"
        await model.load(debounceSearch: true)
        await gate.release()
        await first.value
        XCTAssertEqual(model.feeds.map(\.name), ["MIT Technology Review", "TechCrunch", "The Verge"])
        XCTAssertFalse(model.isLoading)
    }
}

@MainActor
final class HomeReadingModelTests: XCTestCase {
    func testRefreshStartsOneBatchAndUsesServerProgressAndCounts() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        let home = HomeReadingModel(repository: repository, pollDelay: .zero)
        let list = ArticleListModel(stream: .unread, feed: nil, repository: repository)
        await list.load()
        await home.checkPendingResults()
        let initialRequests = await fixture.server.refreshRequests
        XCTAssertEqual(initialRequests.count, 0)

        let gate = ResponseGate()
        await fixture.server.holdNextRefresh(with: gate)
        let first = Task { await home.refresh() }
        await gate.waitForRequest()
        XCTAssertEqual(home.action, .refresh)
        await home.refresh()
        let requests = await fixture.server.refreshRequests
        XCTAssertEqual(requests.count, 1)
        await gate.release()
        await first.value

        let batch = try XCTUnwrap(home.refreshBatch)
        XCTAssertEqual(batch.status, .completed)
        XCTAssertEqual(batch.completedSources, 4)
        XCTAssertEqual(batch.successfulSources, 3)
        XCTAssertEqual(batch.newArticles, 1)
        XCTAssertEqual(batch.sources.map(\.status), [.updated, .notModified, .noNewArticles, .failed])
        XCTAssertEqual(home.reloadRevision, 1)
        XCTAssertFalse(home.hasPendingResult)
        await list.load()
        XCTAssertEqual(list.articles.map(\.id), [23, 21, 11])
    }

    func testLostReadReceiptIsRecoveredAfterRestartWithoutRepeatingTheWrite() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        _ = try await repository.articles(in: .unread)
        let confirmedDetail = try await repository.detail(id: 11)
        await fixture.server.loseNextMarkReadReply()

        let home = HomeReadingModel(repository: repository)
        await home.markAllRead()
        XCTAssertNil(home.markedCount)
        XCTAssertTrue(home.hasPendingResult)
        XCTAssertTrue(try XCTUnwrap(home.error).contains("超时"))
        let prior = await repository.cachedArticles(in: .unread)
        XCTAssertEqual(prior.map(\.id), [21, 11])

        let restarted = fixture.repository()
        let recovered = HomeReadingModel(repository: restarted)
        await fixture.server.addLaterUnreadArticle()
        await recovered.checkPendingResults()
        XCTAssertEqual(recovered.markedCount, 5)
        XCTAssertEqual(recovered.readRevision, 1)
        XCTAssertFalse(recovered.hasPendingResult)
        let requests = await fixture.server.markReadRequests
        let receiptQueries = await fixture.server.markReadReceiptQueries
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(receiptQueries, requests)
        let cached = await restarted.cachedDetail(id: 11)
        XCTAssertEqual(cached, confirmedDetail)
        let unconfirmedUnread = await restarted.cachedArticles(in: .unread)
        XCTAssertTrue(unconfirmedUnread.isEmpty)
        let unread = try await restarted.articles(in: .unread)
        XCTAssertEqual(unread.items.map(\.id), [23])
        let saved = try await restarted.articles(in: .saved)
        XCTAssertEqual(saved.items.map(\.id), [11])
        XCTAssertTrue(try XCTUnwrap(saved.items.first).isRead)
        let detail = try await restarted.detail(id: 11)
        XCTAssertEqual(detail.body, confirmedDetail.body)
        XCTAssertEqual(detail.images, confirmedDetail.images)
        XCTAssertEqual(detail.translation, confirmedDetail.translation)
        let reopened = try await restarted.update(id: 11, change: .read(false))
        XCTAssertFalse(reopened.article.isRead)
    }

    func testLostRefreshResponseResolvesCanonicalBatchWithoutAnotherPost() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        let activeID = UUID()
        await fixture.server.loseNextRefreshReply(canonicalID: activeID)
        let home = HomeReadingModel(repository: repository, pollDelay: .zero)
        await home.refresh()
        XCTAssertNil(home.refreshBatch)
        XCTAssertTrue(home.hasPendingResult)

        let restarted = HomeReadingModel(repository: fixture.repository(), pollDelay: .zero)
        await restarted.checkPendingResults()
        XCTAssertEqual(restarted.refreshBatch?.status, .completed)
        XCTAssertEqual(restarted.refreshBatch?.id, activeID)
        XCTAssertEqual(restarted.refreshBatch?.newArticles, 1)
        XCTAssertEqual(restarted.reloadRevision, 1)
        let posts = await fixture.server.refreshRequests
        let checks = await fixture.server.refreshQueries
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(checks, posts)
    }

    func testOfflineReadActionKeepsLastKnownUnreadAndResumeOnlyChecks() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        _ = try await repository.articles(in: .unread)
        let home = HomeReadingModel(repository: repository)
        await fixture.server.goOffline()
        await home.markAllRead()
        XCTAssertNil(home.markedCount)
        XCTAssertTrue(home.hasPendingResult)
        let cached = await repository.cachedArticles(in: .unread)
        XCTAssertEqual(cached.map(\.id), [21, 11])

        await fixture.server.goOnline()
        await home.checkPendingResults()
        XCTAssertNil(home.markedCount)
        XCTAssertTrue(try XCTUnwrap(home.error).contains("暂未找到"))
        let posts = await fixture.server.markReadRequests
        XCTAssertTrue(posts.isEmpty)
    }

    func testBulkReadRejectsOlderPaginationAndDetailResponses() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        let initial = try await repository.detail(id: 11)
        let pageGate = ResponseGate()
        let detailGate = ResponseGate()
        await fixture.server.holdNextArticlePage(with: pageGate)
        await fixture.server.holdNextDetail(with: detailGate)

        let page = Task { try await repository.articles(in: .unread, cursor: "next-page") }
        await pageGate.waitForRequest()
        let detail = Task { try await repository.detail(id: 11) }
        await detailGate.waitForRequest()
        let receipt = try await repository.markAllRead()
        XCTAssertEqual(receipt.updatedCount, 5)
        await pageGate.release()
        await detailGate.release()
        do {
            _ = try await page.value
            XCTFail("Expected the older page to be discarded")
        } catch is CancellationError {}
        do {
            _ = try await detail.value
            XCTFail("Expected the older detail to be discarded")
        } catch is CancellationError {}
        let cached = await repository.cachedDetail(id: 11)
        XCTAssertEqual(cached, initial)
    }

    func testLateSingleReadResponseRechecksStateAfterBulkRead() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        _ = try await repository.update(id: 11, change: .read(true))
        let gate = ResponseGate()
        await fixture.server.holdNextReadReply(with: gate)
        let single = Task { try await repository.update(id: 11, change: .read(false)) }
        await gate.waitForRequest()
        _ = try await repository.markAllRead()
        await gate.release()

        let reconciled = try await single.value
        XCTAssertTrue(reconciled.article.isRead)
        XCTAssertTrue(reconciled.article.isSaved)
        XCTAssertEqual(reconciled.detail?.translation?.content, "原有译文")
    }

    func testFullTextRequiresExplicitActionAndDoesNotRefetchFullArticle() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        let page = try await repository.articles(in: .unread)
        let article = try XCTUnwrap(page.items.first { $0.id == 11 })
        await fixture.server.useSummaryForDetail()
        let reader = ArticleReaderModel(article: article, repository: repository)
        await reader.load()
        await reader.checkFullTextStatus()
        XCTAssertTrue(try XCTUnwrap(reader.detail).bodyIsSummary)
        XCTAssertNil(reader.fullTextProgress)
        let before = await fixture.server.fullTextRequests
        XCTAssertEqual(before, 0)

        await reader.fetchFullText()
        XCTAssertFalse(try XCTUnwrap(reader.detail).bodyIsSummary)
        XCTAssertEqual(reader.detail?.body, "Explicitly obtained full text")
        XCTAssertTrue(reader.article.isSaved)
        await reader.fetchFullText()
        let after = await fixture.server.fullTextRequests
        XCTAssertEqual(after, 1)
    }

    func testReopenedSummaryChecksTheExistingFullTextJobWithoutPostingAgain() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        let page = try await repository.articles(in: .saved)
        let article = try XCTUnwrap(page.items.first)
        await fixture.server.useSummaryForDetail()
        await fixture.server.setFullTextStatus(.retrying)
        let reader = ArticleReaderModel(article: article, repository: repository)
        await reader.load()
        await reader.checkFullTextStatus()

        XCTAssertTrue(try XCTUnwrap(reader.detail).bodyIsSummary)
        XCTAssertEqual(reader.fullTextProgress?.status, .retrying)
        XCTAssertTrue(reader.hasFullTextToCheck)
        XCTAssertTrue(reader.article.isSaved)

        await fixture.server.setFullTextStatus(.completed)
        await reader.fetchFullText()
        XCTAssertFalse(try XCTUnwrap(reader.detail).bodyIsSummary)
        XCTAssertEqual(reader.detail?.body, "Explicitly obtained full text")
        let posts = await fixture.server.fullTextRequests
        let statusQueries = await fixture.server.fullTextStatusRequests
        XCTAssertEqual(posts, 0)
        XCTAssertEqual(statusQueries, 2)
    }

    func testFullTextFailureKeepsSummaryImagesAndTranslation() async throws {
        let fixture = try makeFixture(for: self)
        let repository = fixture.repository()
        let page = try await repository.articles(in: .saved)
        let article = try XCTUnwrap(page.items.first)
        await fixture.server.useSummaryForDetail(failingFullText: true)
        let reader = ArticleReaderModel(article: article, repository: repository)
        await reader.load()
        let cached = reader.detail
        await reader.fetchFullText()
        XCTAssertEqual(reader.fullTextProgress?.status, .failed)
        XCTAssertEqual(reader.detail, cached)
        XCTAssertTrue(reader.article.isSaved)
    }
}

@MainActor
private func makeFixture(for testCase: XCTestCase, catalogSubscriptions: [Int] = []) throws -> Fixture {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let host = "\(UUID().uuidString.lowercased()).example.test"
    let server = MockServer(feedIDs: [1, 2] + catalogSubscriptions)
    StubProtocol.servers.withLock { $0[host] = server }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubProtocol.self]
    let session = URLSession(configuration: configuration)
    testCase.addTeardownBlock {
        session.invalidateAndCancel()
        _ = StubProtocol.servers.withLock { $0.removeValue(forKey: host) }
        try FileManager.default.removeItem(at: directory)
    }
    return Fixture(server: server, baseURL: URL(string: "https://\(host)")!,
                   cacheURL: directory.appending(path: "reader.json"), session: session)
}

private struct Fixture {
    let server: MockServer
    let baseURL: URL
    let cacheURL: URL
    let session: URLSession

    func repository() -> ReaderRepository {
        ReaderRepository(baseURL: baseURL, cacheURL: cacheURL, session: session)
    }
}

private actor ResponseGate {
    private var waitingForRequest: CheckedContinuation<Void, Never>?
    private var waitingForRelease: CheckedContinuation<Void, Never>?

    func waitForRequest() async {
        if waitingForRelease != nil { return }
        await withCheckedContinuation { waitingForRequest = $0 }
    }

    func hold() async {
        await withCheckedContinuation { continuation in
            waitingForRelease = continuation
            waitingForRequest?.resume()
            waitingForRequest = nil
        }
    }

    func release() {
        waitingForRelease?.resume()
        waitingForRelease = nil
    }
}

private actor MockServer {
    enum CatalogFailure { case service, offline }

    private let date = "2026-11-20T09:00:00Z"
    private var feedIDs: [Int]
    private var offline = false
    private var additionRejected = false
    private var deletionRejected = false
    private var gate: ResponseGate?
    private var catalogFailure: CatalogFailure?
    private var catalogGate: ResponseGate?
    private var additionGate: ResponseGate?
    private var favoriteGate: ResponseGate?
    private var favoriteRejected = false
    private var articlePaging = false
    private var articlePageGate: ResponseGate?
    private var detailGate: ResponseGate?
    private var readReplyGate: ResponseGate?
    private var refreshGate: ResponseGate?
    private var singleFeedRefreshRejected = false
    private var singleFeedRefreshed = false
    private var dropRefreshReply = false
    private var canonicalRefreshID: UUID?
    private var dropMarkReadReply = false
    private var summaryOnly = false
    private var failFullText = false
    private var fullTextStatus: FullTextProgress.Status?
    private var laterUnread = false
    private var readIDs: Set<Int> = [12]
    private var readReceipts: [String: Int] = [:]
    private var savedIDs: Set<Int> = [11]
    private(set) var favoriteChanges: [Bool] = []
    private(set) var additions: [Int] = []
    private(set) var lastCatalogQuery: [String: String] = [:]
    private(set) var singleFeedRefreshRequests = 0
    private(set) var refreshRequests: [String] = []
    private(set) var refreshQueries: [String] = []
    private(set) var markReadRequests: [String] = []
    private(set) var markReadReceiptQueries: [String] = []
    private(set) var fullTextRequests = 0
    private(set) var fullTextStatusRequests = 0

    init(feedIDs: [Int]) { self.feedIDs = feedIDs }

    func goOffline() { offline = true }
    func goOnline() { offline = false }
    func rejectAddition(_ reject: Bool = true) { additionRejected = reject }
    func rejectDeletion(_ reject: Bool = true) { deletionRejected = reject }
    func holdNextFeedList(with gate: ResponseGate) { self.gate = gate }
    func holdNextAddition(with gate: ResponseGate) { additionGate = gate }
    func holdNextFavoriteChange(with gate: ResponseGate) { favoriteGate = gate }
    func rejectFavoriteChange(_ reject: Bool) { favoriteRejected = reject }
    func removeSubscription(_ feedID: Int) { feedIDs.removeAll { $0 == feedID } }
    func failCatalog(with failure: CatalogFailure?) { catalogFailure = failure }
    func holdNextCatalog(with gate: ResponseGate) { catalogGate = gate }
    func enableArticlePaging() { articlePaging = true }
    func holdNextArticlePage(with gate: ResponseGate) { articlePageGate = gate }
    func holdNextDetail(with gate: ResponseGate) { detailGate = gate }
    func holdNextReadReply(with gate: ResponseGate) { readReplyGate = gate }
    func holdNextRefresh(with gate: ResponseGate) { refreshGate = gate }
    func rejectSingleFeedRefresh(_ reject: Bool) { singleFeedRefreshRejected = reject }
    func loseNextRefreshReply(canonicalID: UUID) {
        canonicalRefreshID = canonicalID
        dropRefreshReply = true
    }
    func loseNextMarkReadReply() { dropMarkReadReply = true }
    func addLaterUnreadArticle() { laterUnread = true }
    func useSummaryForDetail(failingFullText: Bool = false) {
        summaryOnly = true
        failFullText = failingFullText
    }
    func setFullTextStatus(_ status: FullTextProgress.Status) { fullTextStatus = status }

    func response(to request: URLRequest) async throws -> (status: Int, body: Data) {
        if offline { throw URLError(.notConnectedToInternet) }
        let url = try XCTUnwrap(request.url)
        switch (request.httpMethod, url.path) {
        case ("GET", "/api/v1/catalog/feeds"):
            let response = try catalogResponse(at: url)
            if let gate = catalogGate {
                catalogGate = nil
                await gate.hold()
            }
            return response
        case ("GET", "/api/v1/feeds"):
            let body = try JSONSerialization.data(withJSONObject: feedIDs.map(feed))
            if let gate {
                self.gate = nil
                await gate.hold()
            }
            return (200, body)
        case ("PUT", let path) where path.hasPrefix("/api/v1/subscriptions/"):
            let id = try XCTUnwrap(Int(url.lastPathComponent))
            additions.append(id)
            if let gate = additionGate {
                additionGate = nil
                await gate.hold()
            }
            if additionRejected { return (503, Data(#"{"message":"服务暂不可用，请稍后重试。"}"#.utf8)) }
            if !feedIDs.contains(id) { feedIDs.append(id) }
            return (200, try JSONSerialization.data(withJSONObject: feed(id)))
        case ("DELETE", let path) where path.hasPrefix("/api/v1/subscriptions/"):
            if deletionRejected { return (503, Data(#"{"message":"服务暂不可用，请稍后重试。"}"#.utf8)) }
            removeSubscription(try XCTUnwrap(Int(url.lastPathComponent)))
            return (204, Data())
        case ("POST", "/api/v1/feeds/1/refresh"):
            singleFeedRefreshRequests += 1
            if let gate = refreshGate {
                refreshGate = nil
                await gate.hold()
            }
            if singleFeedRefreshRejected { return (502, Data(#"{"message":"来源暂不可用。"}"#.utf8)) }
            singleFeedRefreshed = true
            return (200, try JSONSerialization.data(withJSONObject: feed(1)))
        case ("POST", "/api/v1/feeds/refresh"):
            let id = try operationID(from: request)
            refreshRequests.append(id)
            if let gate = refreshGate {
                refreshGate = nil
                await gate.hold()
            }
            if dropRefreshReply {
                dropRefreshReply = false
                throw URLError(.timedOut)
            }
            return (202, try refreshBatch(id: id, finished: false))
        case ("GET", let path) where path.hasPrefix("/api/v1/feeds/refresh/"):
            let id = url.lastPathComponent
            refreshQueries.append(id)
            guard refreshRequests.contains(id) else { return (404, Data()) }
            laterUnread = true
            return (200, try refreshBatch(id: canonicalRefreshID?.uuidString ?? id, finished: true))
        case ("POST", "/api/v1/articles/mark-all-read"):
            let id = try operationID(from: request)
            markReadRequests.append(id)
            if readReceipts[id] == nil {
                let library: Set<Int> = [11, 12, 13, 21, 22, 91]
                readReceipts[id] = library.subtracting(readIDs).count
                readIDs.formUnion(library)
            }
            if dropMarkReadReply {
                dropMarkReadReply = false
                throw URLError(.timedOut)
            }
            return try readReceipt(id: id)
        case ("GET", let path) where path.hasPrefix("/api/v1/articles/mark-all-read/"):
            let id = url.lastPathComponent
            markReadReceiptQueries.append(id)
            return try readReceipt(id: id)
        case (let method, "/api/v1/articles/11/full-text") where method == "GET" || method == "POST":
            if method == "POST" {
                fullTextRequests += 1
                fullTextStatus = failFullText ? .failed : .completed
            } else {
                fullTextStatusRequests += 1
            }
            guard let fullTextStatus else { return (404, Data()) }
            return (200, try JSONSerialization.data(withJSONObject: [
                "article_id": 11, "status": fullTextStatus.rawValue
            ]))
        case ("GET", "/api/v1/articles"):
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let stream = query.first(where: { $0.name == "stream" })?.value
            let loadingNextPage = query.contains(where: { $0.name == "cursor" })
            let firstPage = laterUnread ? [23, 21, 12, 11] : [21, 12, 11]
            let subscribed = (loadingNextPage ? [22, 13] : firstPage).filter {
                feedIDs.contains($0 / 10)
            }
            let ids = switch stream {
            case "all": subscribed
            case "unread": subscribed.filter { !readIDs.contains($0) }
            case "saved": savedIDs.sorted()
            case "feed":
                (loadingNextPage ? [13] : (singleFeedRefreshed ? [14, 12, 11] : [12, 11]))
                    .filter { String($0 / 10) == query.first(where: { $0.name == "feed_id" })?.value }
            default: throw URLError(.unsupportedURL)
            }
            var page: [String: Any] = ["items": ids.map(article)]
            if articlePaging && !loadingNextPage { page["next_cursor"] = "next-page" }
            let response = try JSONSerialization.data(withJSONObject: page)
            if loadingNextPage, let articlePageGate {
                self.articlePageGate = nil
                await articlePageGate.hold()
            }
            return (200, response)
        case ("GET", "/api/v1/articles/11"):
            let response = try articleDetail()
            if let gate = detailGate {
                detailGate = nil
                await gate.hold()
            }
            return (200, response)
        case ("PATCH", "/api/v1/articles/11/state"):
            if let gate = favoriteGate {
                favoriteGate = nil
                await gate.hold()
            }
            let data = try requestBody(request)
            let fields = try JSONDecoder().decode([String: Bool].self, from: data)
            if let read = fields["is_read"] {
                if read { readIDs.insert(11) } else { readIDs.remove(11) }
                let response = try articleDetail()
                if let gate = readReplyGate {
                    readReplyGate = nil
                    await gate.hold()
                }
                return (200, response)
            }
            let saved = try XCTUnwrap(fields["is_saved"])
            favoriteChanges.append(saved)
            if favoriteRejected { return (503, Data(#"{"message":"服务暂不可用，请稍后重试。"}"#.utf8)) }
            if saved { savedIDs.insert(11) } else { savedIDs.remove(11) }
            return (200, try articleDetail())
        default:
            throw URLError(.unsupportedURL)
        }
    }

    private func catalogResponse(at url: URL) throws -> (status: Int, body: Data) {
        switch catalogFailure {
        case .service:
            return (503, Data(#"{"message":"目录暂不可用，请稍后重试。"}"#.utf8))
        case .offline:
            throw URLError(.notConnectedToInternet)
        case nil:
            break
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        lastCatalogQuery = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        let namesAndCategories = [
            ("Al Jazeera English", "World"), ("Ars Technica", "Technology"), ("BBC World", "World"),
            ("MIT Technology Review", "Technology"), ("NASA", "Science"), ("Nature", "Science"),
            ("ScienceDaily", "Science"), ("TechCrunch", "Technology"),
            ("The Guardian World", "World"), ("The Verge", "Technology")
        ]
        let query = lastCatalogQuery["q"]
        let category = lastCatalogQuery["category"]
        let matching = namesAndCategories.enumerated().compactMap { index, source -> [String: Any]? in
            let (name, group) = source
            let keywords: [String] = switch name {
            case "NASA": ["太空探索", "Space exploration"]
            case "MIT Technology Review", "TechCrunch", "The Verge": ["人工智能", "AI"]
            default: []
            }
            if let category, group != category { return nil }
            if let query, !name.contains(query), !keywords.contains(query) { return nil }
            let isNASA = name == "NASA"
            let isArs = name == "Ars Technica"
            return [
                "feed_id": index + 101, "name": name,
                "description": isNASA ? "美国国家航空航天局发布的航天任务、太空探索和科学研究动态。" : "",
                "category": group, "keywords": keywords, "country": "US", "language": "en",
                "icon_url": isArs ? "https://example.test/ars.png" as Any : NSNull(),
                "feed_url": isNASA ? "https://www.nasa.gov/news-release/feed/"
                    : "https://example.test/catalog/\(index)",
                "is_subscribed": feedIDs.contains(index + 101)
            ]
        }
        let limit = Int(lastCatalogQuery["limit"] ?? "") ?? 30
        let offset = Int(lastCatalogQuery["offset"] ?? "") ?? 0
        let page = Array(matching.dropFirst(offset).prefix(limit))
        return (200, try JSONSerialization.data(withJSONObject: page))
    }

    private func feed(_ id: Int) -> [String: Any] {
        ["id": id, "url": "https://example.test/\(id).xml", "title": "Feed \(id)",
         "description": "", "fetched_at": date]
    }

    private func article(_ id: Int) -> [String: Any] {
        ["id": id, "feed_id": id / 10, "feed_title": "Feed \(id / 10)",
         "title": "Article \(id)", "summary": "", "sort_at": date,
         "url": "https://example.test/articles/\(id)",
         "is_read": readIDs.contains(id), "saved_at": savedIDs.contains(id) ? date as Any : NSNull()]
    }

    private func articleDetail() throws -> Data {
        var detail = article(11)
        let hasFullText = fullTextStatus == .completed
        detail["body"] = hasFullText ? "Explicitly obtained full text" : "Original article body"
        detail["body_is_summary"] = summaryOnly && !hasFullText
        detail["image_urls"] = ["https://images.example.test/11.png"]
        detail["translation"] = hasFullText ? NSNull() :
            ["translated_content": "原有译文", "translated_at": date] as Any
        return try JSONSerialization.data(withJSONObject: detail)
    }

    private func operationID(from request: URLRequest) throws -> String {
        let payload = try JSONDecoder().decode([String: String].self, from: requestBody(request))
        return try XCTUnwrap(payload["operation_id"])
    }

    private func readReceipt(id: String) throws -> (status: Int, body: Data) {
        guard let count = readReceipts[id] else { return (404, Data()) }
        return (200, try JSONSerialization.data(withJSONObject: ["operation_id": id, "updated_count": count]))
    }

    private func refreshBatch(id: String, finished: Bool) throws -> Data {
        let statuses = finished ? ["updated", "not_modified", "no_new_articles", "failed"] :
            ["queued", "queued", "queued", "queued"]
        let sources: [[String: Any]] = statuses.enumerated().map { index, status in
            ["feed_id": index + 1, "title": "Feed \(index + 1)", "status": status,
             "new_articles": status == "updated" ? 1 : 0]
        }
        return try JSONSerialization.data(withJSONObject: [
            "id": id, "status": finished ? "completed" : "queued",
            "total_sources": 4, "completed_sources": finished ? 4 : 0,
            "new_articles": finished ? 1 : 0, "successful_sources": finished ? 3 : 0,
            "sources": sources
        ])
    }

    private func requestBody(_ request: URLRequest) throws -> Data {
        if let body = request.httpBody { return body }

        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 256)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count == 0 { return body }
            guard count > 0 else { throw stream.streamError ?? URLError(.cannotDecodeContentData) }
            body.append(contentsOf: buffer.prefix(count))
        }
    }
}

private final class StubProtocol: URLProtocol, @unchecked Sendable {
    static let servers = OSAllocatedUnfairLock(initialState: [String: MockServer]())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Task {
            do {
                let url = try XCTUnwrap(request.url)
                let server = try XCTUnwrap(Self.servers.withLock { $0[url.host ?? ""] })
                let result = try await server.response(to: request)
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: result.status,
                                                            httpVersion: nil, headerFields: nil))
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !result.body.isEmpty { client?.urlProtocol(self, didLoad: result.body) }
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {}
}
