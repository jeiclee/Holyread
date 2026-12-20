import Foundation
import XCTest
import os
@testable import Holyread

@MainActor
final class ArticleReaderTests: XCTestCase {
    func testDecodesImageURLsInOrder() throws {
        let detail = try decodeDetail(detailJSON(images: ["https://images.reader.test/b.png",
                                                          "https://images.reader.test/a.png"]))
        XCTAssertEqual(detail.images.map(\.url.lastPathComponent), ["b.png", "a.png"])
    }

    func testMissingImageFieldDecodes() throws {
        XCTAssertEqual(try decodeDetail(detailJSON()).images, [])
    }

    func testEmptyImageArrayDecodes() throws {
        XCTAssertEqual(try decodeDetail(detailJSON(images: [])).images, [])
    }

    func testBadImageEntriesDoNotInvalidateBody() throws {
        let detail = try decodeDetail(detailJSON(images: [NSNull(), 27, "not a URL", "file:///tmp/a.png",
                                                          "https://127.0.0.1/a", "https://images.reader.test/ok"]))
        XCTAssertEqual(detail.body, "正文")
        XCTAssertEqual(detail.images.map(\.url.lastPathComponent), ["ok"])
    }

    func testOlderOfflineCacheLoadsWithoutImageField() async throws {
        let fixture = try makeFixture(initial: detailJSON())
        let detail = try decodeDetail(detailJSON(body: "缓存正文", translation: "旧缓存译文"))
        let encoded = try JSONEncoder().encode(detail)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "imageURLs")
        let snapshot: [String: Any] = ["subscriptions": [], "articles": [:], "details": ["1": legacy]]
        try JSONSerialization.data(withJSONObject: snapshot).write(to: fixture.cacheURL)
        let cached = await fixture.repository().cachedDetail(id: 1)
        XCTAssertEqual(cached?.body, "缓存正文")
        XCTAssertEqual(cached?.images, [])
        XCTAssertEqual(cached?.translation?.content, "旧缓存译文")
    }

    func testCachePreservesExactImageSourceForProxyKey() async throws {
        let source = "https://images.reader.test/资料.png?size=full"
        let fixture = try makeFixture(initial: detailJSON(images: [source]))
        let fetched = try await fixture.repository().detail(id: 1)
        let cached = await fixture.repository().cachedDetail(id: 1)
        XCTAssertEqual(fetched.images.first?.rawValue, source)
        XCTAssertEqual(cached?.images.first?.rawValue, source)
    }

    func testEmptyBodyIsNotReadable() throws {
        XCTAssertFalse(try decodeDetail(detailJSON(body: "")).hasReadableBody)
    }

    func testWhitespaceBodyIsNotReadable() throws {
        XCTAssertFalse(try decodeDetail(detailJSON(body: " \n\t　")).hasReadableBody)
    }

    func testRefreshReplacesSummaryImagesAndTranslationInCache() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: "摘要", summaryOnly: true,
                                                          translation: "摘要译文"))
        let model = fixture.reader()
        await model.load()
        XCTAssertEqual(model.detail?.bodyIsSummary, true)
        XCTAssertTrue(model.showingTranslation)

        await fixture.server.setDetail(try detailJSON(body: "更新后的完整正文",
                                                     images: ["https://images.reader.test/new.jpg"]))
        await model.load()
        XCTAssertEqual(model.detail?.body, "更新后的完整正文")
        XCTAssertEqual(model.detail?.bodyIsSummary, false)
        XCTAssertNil(model.detail?.translation)
        XCTAssertFalse(model.showingTranslation)

        let restarted = await fixture.repository().cachedDetail(id: 1)
        XCTAssertEqual(restarted?.body, "更新后的完整正文")
        XCTAssertEqual(restarted?.images.map(\.url.lastPathComponent), ["new.jpg"])
        XCTAssertNil(restarted?.translation)
    }

    func testRefreshFailureKeepsLastReadableDetail() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: "缓存正文", translation: "缓存译文"))
        let model = fixture.reader()
        await model.load()
        let before = model.detail
        await fixture.server.failDetail()
        await model.load()
        XCTAssertEqual(model.detail, before)
        XCTAssertNotNil(model.error)
        XCTAssertFalse(model.loading)
    }

    func testRepeatedRefreshDoesNotStartSecondRequest() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: "可读缓存"))
        let model = fixture.reader()
        await model.load()
        let gate = await fixture.server.delayNext("GET")
        defer { Task { await gate.release() } }
        let loading = Task { await model.load() }
        await waitForRequest(gate)
        XCTAssertTrue(model.loading)
        XCTAssertEqual(model.detail?.body, "可读缓存")
        await model.load()
        let counts = await fixture.server.getCount
        XCTAssertEqual(counts, 2)
        await gate.release()
        await loading.value
    }

    func testUnchangedDetailKeepsRevision() async throws {
        let fixture = try makeFixture(initial: detailJSON())
        let repo = fixture.repository()
        let before = try await repo.detail(id: 1)
        let after = try await repo.detail(id: 1)
        XCTAssertEqual(after.repositoryRevision, before.repositoryRevision)
    }

    func testOlderGetCannotReplaceNewerDetail() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: "旧摘要", summaryOnly: true,
                                                          translation: "旧译文"))
        let repo = fixture.repository()
        let gate = await fixture.server.delayNext("GET")
        defer { Task { await gate.release() } }
        let first = Task { try await repo.detail(id: 1) }
        await waitForRequest(gate)
        await fixture.server.setDetail(try detailJSON(body: "新正文", images: ["https://images.reader.test/new"]))
        let newer = try await repo.detail(id: 1)
        await gate.release()
        let late = try await first.value
        XCTAssertEqual(late, newer)
        XCTAssertEqual(late.body, "新正文")
        XCTAssertNil(late.translation)
    }

    func testOlderGetReturningFirstDoesNotWriteWhileNewerGetIsPending() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: "旧正文"))
        let repo = fixture.repository()
        let firstGate = await fixture.server.delayNext("GET")
        defer { Task { await firstGate.release() } }
        let first = Task { try await repo.detail(id: 1) }
        await waitForRequest(firstGate)

        await fixture.server.setDetail(try detailJSON(body: "最新正文"))
        let secondGate = await fixture.server.delayNext("GET")
        defer { Task { await secondGate.release() } }
        let second = Task { try await repo.detail(id: 1) }
        await waitForRequest(secondGate)

        await firstGate.release()
        await assertSuperseded(first)
        let pending = await repo.cachedDetail(id: 1)
        XCTAssertNil(pending)
        await secondGate.release()
        let newest = try await second.value
        let cached = await repo.cachedDetail(id: 1)
        XCTAssertEqual(cached, newest)
        XCTAssertEqual(newest.body, "最新正文")
    }

    func testLateGetCannotRecreateEvictedDetailIncludingOldImagesAndTranslation() async throws {
        let fixture = try makeFixture(initial: detailJSON(
            body: "旧摘要", summaryOnly: true, images: ["https://images.reader.test/old.jpg"],
            translation: "旧摘要译文"
        ))
        let repo = fixture.repository()
        let gate = await fixture.server.delayNext("GET")
        defer { Task { await gate.release() } }
        let old = Task { try await repo.detail(id: 1) }
        await waitForRequest(gate)

        await fixture.server.setDetail(try detailJSON(
            body: "完整正文", images: ["https://images.reader.test/new.jpg"], translation: "全文译文"
        ))
        let latest = try await repo.detail(id: 1)
        let recorded = await repo.cachedDetail(id: 1)
        XCTAssertEqual(recorded, latest)
        XCTAssertEqual(recorded?.body, "完整正文")
        XCTAssertEqual(recorded?.images.map(\.url.lastPathComponent), ["new.jpg"])
        XCTAssertEqual(recorded?.translation?.content, "全文译文")

        try await evictFirstArticle(from: repo)
        await gate.release()
        await assertSuperseded(old)
        let cached = await repo.cachedDetail(id: 1)
        let restarted = await fixture.repository().cachedDetail(id: 1)
        XCTAssertNil(cached)
        XCTAssertNil(restarted)
        let reloaded = try await repo.detail(id: 1)
        XCTAssertEqual(reloaded, latest)
    }

    func testEvictionAfterRepeatedRefreshesRejectsAllRemainingOldRequests() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: "最早正文"))
        let repo = fixture.repository()
        let firstGate = await fixture.server.delayNext("GET")
        defer { Task { await firstGate.release() } }
        let first = Task { try await repo.detail(id: 1) }
        await waitForRequest(firstGate)

        await fixture.server.setDetail(try detailJSON(body: "中间正文"))
        let secondGate = await fixture.server.delayNext("GET")
        defer { Task { await secondGate.release() } }
        let second = Task { try await repo.detail(id: 1) }
        await waitForRequest(secondGate)

        for version in 1...3 {
            await fixture.server.setDetail(try detailJSON(body: "刷新版本 \(version)"))
            let refreshed = try await repo.detail(id: 1)
            XCTAssertEqual(refreshed.body, "刷新版本 \(version)")
        }
        try await evictFirstArticle(from: repo)
        await firstGate.release()
        await assertSuperseded(first)
        await secondGate.release()
        await assertSuperseded(second)
        let cached = await repo.cachedDetail(id: 1)
        XCTAssertNil(cached)
    }

    func testSwitchingArticlesKeepsArrivingDetailsSeparate() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: "第一篇", translation: "第一篇译文"))
        let repo = fixture.repository()
        let gate = await fixture.server.delayNext("GET")
        defer { Task { await gate.release() } }
        let first = Task { try await repo.detail(id: 1) }
        await waitForRequest(gate)

        let active = try await repo.detail(id: 2)
        XCTAssertEqual(active.body, "文章 2 的正文")
        await gate.release()
        let previous = try await first.value
        let activeAfter = await repo.cachedDetail(id: 2)
        XCTAssertEqual(previous.article.id, 1)
        XCTAssertEqual(previous.translation?.content, "第一篇译文")
        XCTAssertEqual(activeAfter, active)
        XCTAssertNil(activeAfter?.translation)
    }

    func testCancelledRefreshCannotWriteItsLateResponse() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: "已确认正文", translation: "已确认译文"))
        let repo = fixture.repository()
        let before = try await repo.detail(id: 1)
        await fixture.server.setDetail(try detailJSON(body: "被取消的结果"))
        let gate = await fixture.server.delayNext("GET")
        defer { Task { await gate.release() } }
        let refresh = Task { try await repo.detail(id: 1) }
        await waitForRequest(gate)

        refresh.cancel()
        await gate.release()
        await assertSuperseded(refresh)
        let cached = await repo.cachedDetail(id: 1)
        let restarted = await fixture.repository().cachedDetail(id: 1)
        XCTAssertEqual(cached, before)
        XCTAssertEqual(restarted, before)
    }

    func testFailedNewerRefreshKeepsConfirmedCacheWithOlderGetStillInFlight() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: "已确认正文", translation: "已确认译文"))
        let repo = fixture.repository()
        let confirmed = try await repo.detail(id: 1)
        await fixture.server.setDetail(try detailJSON(body: "旧请求的响应"))
        let gate = await fixture.server.delayNext("GET")
        defer { Task { await gate.release() } }
        let old = Task { try await repo.detail(id: 1) }
        await waitForRequest(gate)
        await fixture.server.failDetail()
        do {
            _ = try await repo.detail(id: 1)
            XCTFail("Expected the service error")
        } catch ReaderError.service {
        }
        await gate.release()
        await assertSuperseded(old)
        let cached = await repo.cachedDetail(id: 1)
        XCTAssertEqual(cached, confirmed)
    }

    func testOlderArticleStateResponseDoesNotRestoreOldBody() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: "旧摘要", summaryOnly: true, read: true))
        let repo = fixture.repository()
        let gate = await fixture.server.delayNext("PATCH")
        defer { Task { await gate.release() } }
        let state = Task { try await repo.update(id: 1, change: .read(true)) }
        await waitForRequest(gate)
        await fixture.server.setDetail(try detailJSON(body: "新正文", images: ["https://images.reader.test/new"]))
        _ = try await repo.detail(id: 1)
        await gate.release()
        let result = try await state.value
        let updated = try XCTUnwrap(result.detail)
        XCTAssertEqual(updated.body, "新正文")
        XCTAssertTrue(updated.article.isRead)
        XCTAssertEqual(updated.images.count, 1)
    }

    func testLateSavedStateResponseKeepsEditWithoutRecreatingEvictedDetail() async throws {
        let fixture = try makeFixture(initial: detailJSON(
            body: "旧正文", translation: "旧译文", saved: true
        ))
        let repo = fixture.repository()
        let gate = await fixture.server.delayNext("PATCH")
        defer { Task { await gate.release() } }
        let save = Task { try await repo.update(id: 1, change: .saved(true)) }
        await waitForRequest(gate)

        await fixture.server.setDetail(try detailJSON(body: "新正文", read: true))
        _ = try await repo.detail(id: 1)
        try await evictFirstArticle(from: repo)
        await gate.release()

        let result = try await save.value
        XCTAssertTrue(result.article.isSaved)
        XCTAssertTrue(result.article.isRead)
        XCTAssertNil(result.detail)
        let saved = await repo.cachedArticles(in: .saved)
        XCTAssertEqual(saved.map(\.id), [1])
        let cached = await repo.cachedDetail(id: 1)
        XCTAssertNil(cached)
    }

    func testExplicitTranslationUsesTheSelectedModelAndCachesIt() async throws {
        let fixture = try makeFixture(initial: detailJSON())
        try await fixture.configureModel()
        let model = fixture.reader()
        await model.load()
        let before = await fixture.server.modelRequests.count
        XCTAssertEqual(before, 0)
        await model.translate()
        XCTAssertEqual(model.detail?.preferredTranslation?.content, "本机模型译文")
        XCTAssertTrue(model.showingTranslation)
        model.toggleTranslation()
        XCTAssertFalse(model.showingTranslation)
        let resumed = fixture.reader()
        await resumed.load()
        XCTAssertEqual(resumed.detail?.preferredTranslation?.content, "本机模型译文")
        await resumed.translate()
        let requests = await fixture.server.modelRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.model, "fixture-chat")
        XCTAssertEqual(requests.first?.messages.last?.content, "阅读示例\n\n正文")
        XCTAssertNil(requests.first?.translationOptions)
        let persisted = try String(contentsOf: fixture.cacheURL, encoding: .utf8)
        XCTAssertFalse(persisted.contains("fixture-api-key"))
        XCTAssertFalse(persisted.contains(try XCTUnwrap(fixture.modelBaseURL.host)))
    }

    func testLateTranslationCannotAttachToRefreshedBody() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: "待翻译摘要", summaryOnly: true))
        try await fixture.configureModel()
        let model = fixture.reader()
        await model.load()
        let reply = await fixture.server.delayNext("POST")
        defer { Task { await reply.release() } }
        let translation = Task { await model.translate() }
        await waitForRequest(reply)
        await fixture.server.setDetail(try detailJSON(body: "新正文", images: ["https://images.reader.test/new"]))
        await model.load()
        XCTAssertEqual(model.detail?.body, "新正文")
        await reply.release()
        await translation.value

        XCTAssertNil(model.detail?.translation)
        XCTAssertNil(model.detail?.deviceTranslation)
        XCTAssertFalse(model.showingTranslation)
        XCTAssertNotNil(model.translationError)
        let cache = await fixture.repository().cachedDetail(id: 1)
        XCTAssertEqual(cache?.body, "新正文")
        XCTAssertNil(cache?.translation)
        XCTAssertNil(cache?.deviceTranslation)
    }

    func testTranslationKeepsCurrentServerTranslationAfterSourceChanges() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: "旧摘要", summaryOnly: true))
        try await fixture.configureModel()
        let model = fixture.reader()
        await model.load()
        let gate = await fixture.server.delayNext("POST")
        defer { Task { await gate.release() } }
        let translating = Task { await model.translate() }
        await waitForRequest(gate)
        await fixture.server.setDetail(try detailJSON(body: "新版正文", translation: "新版译文"))
        await gate.release()
        await translating.value
        XCTAssertEqual(model.detail?.body, "新版正文")
        XCTAssertEqual(model.detail?.translation?.content, "新版译文")
        XCTAssertNil(model.detail?.deviceTranslation)
        XCTAssertTrue(model.showingTranslation)
    }

    func testSuccessfulModelReplyDoesNotReplaceANewerBody() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: "旧内容"))
        try await fixture.configureModel()
        let model = fixture.reader()
        await model.load()
        await fixture.server.setTranslationFollowup(try detailJSON(body: "更新正文"))
        await model.translate()
        XCTAssertEqual(model.detail?.body, "更新正文")
        XCTAssertNil(model.detail?.preferredTranslation)
        XCTAssertNotNil(model.translationError)
    }

    func testWhitespaceBodyNeverRequestsTranslation() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: " \t\n"))
        try await fixture.configureModel()
        let model = fixture.reader()
        await model.load()
        await model.translate()
        let count = await fixture.server.modelRequests.count
        XCTAssertEqual(count, 0)
    }

    func testSummaryTranslationRemainsPairedWithItsSummary() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: "RSS 摘要", summaryOnly: true,
                                                          translation: "摘要译文"))
        let model = fixture.reader()
        await model.load()
        XCTAssertEqual(model.detail?.bodyIsSummary, true)
        XCTAssertEqual(model.detail?.translation?.content, "摘要译文")
        XCTAssertTrue(model.showingTranslation)
    }

    func testMissingConfigurationKeepsLegacyTranslationWithoutCallingAModel() async throws {
        let fixture = try makeFixture(initial: detailJSON(translation: "已有译文"))
        let model = fixture.reader()
        await model.load()
        await model.translate()
        XCTAssertNil(model.translationProfile)
        XCTAssertEqual(model.detail?.preferredTranslation?.content, "已有译文")
        XCTAssertEqual(model.translationError, DeviceTranslationError.notConfigured.localizedDescription)
        let requests = await fixture.server.modelRequests
        XCTAssertTrue(requests.isEmpty)
    }

    func testQwenMTUsesTranslationOptionsAndDoesNotDropLongText() async throws {
        let body = String(repeating: "这是一段长文。\n\n", count: 400)
        let fixture = try makeFixture(initial: detailJSON(body: body))
        try await fixture.configureModel("qwen-mt-flash")
        let model = fixture.reader()
        await model.load()
        await model.translate()
        let requests = await fixture.server.modelRequests
        XCTAssertGreaterThan(requests.count, 1)
        XCTAssertTrue(requests.allSatisfy { $0.model == "qwen-mt-flash" && $0.messages.map(\.role) == ["user"] })
        XCTAssertTrue(requests.allSatisfy { $0.translationOptions == ["source_lang": "auto", "target_lang": "Chinese"] })
        let chunks = requests.compactMap { $0.messages.first?.content }
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 2200 })
        XCTAssertEqual(chunks.joined(), ("阅读示例\n\n" + body).trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertNotNil(model.detail?.deviceTranslation)
    }

    func testOlderModelReplyIsDiscardedAfterSettingsChange() async throws {
        let fixture = try makeFixture(initial: detailJSON())
        let repository = fixture.repository()
        try await fixture.configureModel(repository: repository)
        let model = fixture.reader(repository: repository)
        await model.load()
        let gate = await fixture.server.delayNext("POST")
        defer { Task { await gate.release() } }
        let translation = Task { await model.translate() }
        await waitForRequest(gate)
        _ = try await repository.saveTranslationProfile(address: fixture.modelBaseURL.absoluteString,
                                                        model: "other-model", apiKey: "")
        await gate.release()
        await translation.value
        XCTAssertNil(model.detail?.deviceTranslation)
        XCTAssertEqual(model.translationError, DeviceTranslationError.settingsChanged.localizedDescription)
        await model.reloadTranslationProfile()
        await model.translate()
        XCTAssertEqual(model.detail?.deviceTranslation?.model, "other-model")
    }

    func testChangingModelKeepsPriorTranslationReadableButAllowsNewRequest() async throws {
        let fixture = try makeFixture(initial: detailJSON())
        let repository = fixture.repository()
        try await fixture.configureModel(repository: repository)
        let model = fixture.reader(repository: repository)
        await model.load()
        await model.translate()
        XCTAssertTrue(model.hasCurrentTranslation)
        _ = try await repository.saveTranslationProfile(address: fixture.modelBaseURL.absoluteString,
                                                        model: "other-model", apiKey: "")
        await model.reloadTranslationProfile()
        XCTAssertFalse(model.hasCurrentTranslation)
        XCTAssertEqual(model.detail?.deviceTranslation?.model, "fixture-chat")
        await model.translate()
        XCTAssertTrue(model.hasCurrentTranslation)
        XCTAssertEqual(model.detail?.deviceTranslation?.model, "other-model")
        let models = await fixture.server.modelRequests.map(\.model)
        XCTAssertEqual(models, ["fixture-chat", "other-model"])
    }

    func testProviderErrorsKeepTheOriginalAndDoNotCachePartialTranslations() async throws {
        let fixture = try makeFixture(initial: detailJSON(body: "原文"))
        try await fixture.configureModel()
        let model = fixture.reader()
        await model.load()
        await fixture.server.setModelReply(MockReply(status: 401, body: Data("fixture service details".utf8)))
        await model.translate()
        XCTAssertEqual(model.translationError, DeviceTranslationError.authentication.localizedDescription)
        await fixture.server.setModelReply(MockReply(status: 200, body: Data(
            #"{"choices":[{"finish_reason":"length","message":{"content":"半段译文"}}]}"#.utf8)))
        await model.translate()
        XCTAssertEqual(model.translationError, DeviceTranslationError.incomplete.localizedDescription)
        XCTAssertEqual(model.detail?.body, "原文")
        XCTAssertNil(model.detail?.deviceTranslation)
        XCTAssertFalse(model.showingTranslation)
    }

    func testModelAddressValidationAndCredentialReuse() throws {
        for address in ["http://model.reader.test/v1", "https://user:example@model.reader.test/v1",
                        "https://model.reader.test/v1?key=fixture", "https://model.reader.test/v1#section"] {
            XCTAssertThrowsError(try TranslationProfile(address: address, model: "fixture-chat"))
        }
        let store = MemoryTranslationCredentials()
        let service = DeviceTranslationService(store: store)
        let profile = try service.save(address: "https://MODEL.reader.test/v1/", model: "fixture-chat",
                                       apiKey: "fixture-api-key")
        XCTAssertEqual(profile.endpoint.absoluteString, "https://model.reader.test/v1/chat/completions")
        XCTAssertEqual(store.load()?.profile, profile)
        XCTAssertEqual(store.load()?.apiKey, "fixture-api-key")
        _ = try service.save(address: profile.endpoint.absoluteString, model: "second-model", apiKey: "")
        XCTAssertEqual(store.load()?.profile.model, "second-model")
        XCTAssertThrowsError(try service.save(address: "https://other.reader.test/v1", model: "second-model", apiKey: ""))
        XCTAssertEqual(store.load()?.profile.endpoint, profile.endpoint)
    }

    func testKeychainRoundTrip() throws {
        let account = "xctest-\(UUID().uuidString)"
        let store = KeychainTranslationCredentials(account: account)
        let service = DeviceTranslationService(store: store)
        defer { try? store.remove() }
        let profile = try service.save(address: "https://model.reader.test/v1", model: "fixture-chat",
                                       apiKey: "fixture-api-key")
        let reopened = KeychainTranslationCredentials(account: account)
        XCTAssertEqual(try reopened.load()?.profile, profile)
        XCTAssertEqual(try reopened.load()?.apiKey, "fixture-api-key")
        try service.remove()
        XCTAssertNil(try reopened.load())
    }

    func testProgressClampsAndHidesForShortContent() {
        XCTAssertNil(ArticleScrollMetrics(height: 400, top: 0).progress(in: 800))
        XCTAssertEqual(ArticleScrollMetrics(height: 2000, top: -500).progress(in: 1000), 0.5)
        XCTAssertEqual(ArticleScrollMetrics(height: 2000, top: -1100).progress(in: 1000), 1)
        XCTAssertEqual(ArticleScrollMetrics(height: 2000, top: 50).progress(in: 1000), 0)
    }

    private func evictFirstArticle(from repo: ReaderRepository) async throws {
        let before = await repo.cachedDetail(id: 1)
        XCTAssertNotNil(before)
        // Equal publication dates make article 1 the oldest entry by ID.
        for id in 2...41 { _ = try await repo.detail(id: id) }
        let evicted = await repo.cachedDetail(id: 1)
        let newest = await repo.cachedDetail(id: 41)
        XCTAssertNil(evicted)
        XCTAssertNotNil(newest)
    }

    private func assertSuperseded(_ request: Task<ArticleDetail, any Error>) async {
        do {
            _ = try await request.value
            XCTFail("Obsolete request returned article content")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private func makeFixture(initial: Data) throws -> ReaderFixture {
        let server = ReaderFixtureServer(detail: initial)
        let host = UUID().uuidString.lowercased() + ".reader.test"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(host, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = ReaderFixtureProtocol.configuration(for: host) { request in
            try await server.response(to: request)
        }
        let modelHost = UUID().uuidString.lowercased() + ".model.reader.test"
        let modelConfig = ReaderFixtureProtocol.configuration(for: modelHost) { request in
            try await server.response(to: request)
        }
        let deviceTranslation = DeviceTranslationService(store: MemoryTranslationCredentials(), configuration: modelConfig)
        let session = URLSession(configuration: config)
        addTeardownBlock {
            ReaderFixtureProtocol.remove(host)
            ReaderFixtureProtocol.remove(modelHost)
            session.invalidateAndCancel()
            try? FileManager.default.removeItem(at: directory)
        }
        return ReaderFixture(server: server, baseURL: URL(string: "https://" + host)!,
                             cacheURL: directory.appendingPathComponent("reader.json"), session: session,
                             modelBaseURL: URL(string: "https://\(modelHost)/v1")!, deviceTranslation: deviceTranslation)
    }
}

@MainActor
final class ArticleImageTests: XCTestCase {
    private let host = UUID().uuidString.lowercased() + ".reader.test"
    private var baseURL: URL { URL(string: "https://\(host)/reader")! }
    private let source = ArticleImageSource("https://images.reader.test/photo.png")!
    private let sourceKey = "ebeab32ee1139792bcbaf4e636cf6a647ca1cd3ee06b49b4d652309d285555fe"
    private let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAEAAAAAoCAIAAADBrGu+AAAAWUlEQVR4nO3PUQkAIBTAwJfGdMYyqCH8OITBAtxm7fN1wwUNaEEDWtCAFjSgBQ1oQQNa0IAWNKAFDWhBA1rQgBY0oAUNaEEDWtCAFjSgBQ1oQQNa0IAWPHYBFUwctWPAv48AAAAASUVORK5CYII=")!

    func testLoadsRasterImageWithoutCredentials() async throws {
        let data = png
        let host = host
        let key = sourceKey
        let loader = makeLoader { request in
            XCTAssertEqual(request.url?.host, host)
            XCTAssertEqual(request.url?.path, "/reader/api/v1/articles/41/images/\(key)")
            XCTAssertNil(request.url?.query)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            return .image(data)
        }
        let loaded = try await loader.load(articleID: 41, source: source, baseURL: baseURL)
        XCTAssertEqual(loaded.width, 64)
        XCTAssertEqual(loaded.height, 40)
    }

    func testHTTPFailureReturnsImageOnlyError() async {
        let loader = makeLoader { _ in MockReply(status: 404, body: Data()) }
        await assertImageError(.unavailable, from: loader)
    }

    func testRejectsLocalAndCredentialedSourceURLsBeforeRequest() {
        for text in ["http://images.reader.test/a", "https://user:pass@images.reader.test/a", "https://localhost/image",
                     "https://127.1/image", "https://2130706433/image", "https://10.0.0.4/image",
                     "https://[::1]/image", "https://[::ffff:192.168.0.10]/a", "https://device.local/image"] {
            XCTAssertNil(ArticleImageSource(text), "Unsafe image entered the gallery")
        }
    }

    func testRejectsInsecureAndCredentialedProxyBase() async {
        let loader = makeLoader { _ in
            XCTFail("Insecure proxy base reached transport")
            return MockReply(status: 200, body: Data())
        }
        for value in ["http://\(host)", "https://fixture:fixture@\(host)", "https://\(host)/?url=example"] {
            await assertImageError(.unsafeAddress, from: loader, apiBase: URL(string: value)!)
        }
    }

    func testProxyBlockedAddressFailsWithoutContactingImageOrigin() async {
        let host = host
        let loader = makeLoader { request in
            XCTAssertEqual(request.url?.host, host)
            return MockReply(status: 502, body: Data(#"{"code":"image_source_blocked"}"#.utf8))
        }
        await assertImageError(.unavailable, from: loader)
    }

    func testRedirectToPrivateAddressIsRejected() async {
        let host = host
        let loader = makeLoader { request in
            XCTAssertEqual(request.url?.host, host)
            return MockReply(status: 302, body: Data(), headers: ["Location": "https://10.0.0.4/image"])
        }
        await assertImageError(.unsafeAddress, from: loader)
    }

    func testRedirectToPublicOriginIsAlsoRejected() async {
        let host = host
        let loader = makeLoader { request in
            XCTAssertEqual(request.url?.host, host)
            return MockReply(status: 302, body: Data(), headers: ["Location": "https://images.reader.test/photo.png"])
        }
        await assertImageError(.unsafeAddress, from: loader)
    }

    func testEnforcesContentLengthAndStreamingLimits() async {
        let overHeader = makeLoader(maximumBytes: 32) { _ in
            MockReply(status: 200, body: Data(), headers: ["Content-Type": "image/png", "Content-Length": "200"])
        }
        await assertImageError(.tooLarge, from: overHeader)

        let data = png
        let streamed = makeLoader(maximumBytes: 32) { _ in .image(data) }
        await assertImageError(.tooLarge, from: streamed)
    }

    func testProxyNonImageAndUndecodableBytesFailSafely() async {
        let html = makeLoader { _ in
            MockReply(status: 200, body: Data(), headers: ["Content-Type": "text/html"])
        }
        await assertImageError(.unsupportedFormat, from: html)
        let broken = makeLoader { _ in .image(Data("invalid image".utf8)) }
        await assertImageError(.unsupportedFormat, from: broken)
    }

    func testMultipleImagesFailIndependently() async throws {
        let data = png
        let key = sourceKey
        let loader = makeLoader { request in
            request.url?.lastPathComponent == key ? .image(data) : MockReply(status: 404, body: Data())
        }
        let failed = ArticleImageSource("https://images.reader.test/missing.png")!
        let good = source
        let base = baseURL
        async let success = loader.load(articleID: 41, source: good, baseURL: base)
        await assertImageError(.unavailable, from: loader, image: failed)
        let loaded = try await success
        XCTAssertEqual(loaded.width, 64)
    }

    private func makeLoader(maximumBytes: Int = 8192,
                            reply: @escaping ReaderFixtureProtocol.Handler) -> ArticleImageLoader {
        let host = host
        let configuration = ReaderFixtureProtocol.configuration(for: host, reply)
        configuration.httpAdditionalHeaders = ["Authorization": "Bearer fixture-only", "Cookie": "fixture=local"]
        addTeardownBlock { ReaderFixtureProtocol.remove(host) }
        return ArticleImageLoader(configuration: configuration, maximumBytes: maximumBytes)
    }

    private func assertImageError(_ expected: ArticleImageLoader.LoadError,
                                  from loader: ArticleImageLoader, image: ArticleImageSource? = nil,
                                  apiBase: URL? = nil) async {
        do {
            _ = try await loader.load(articleID: 41, source: image ?? source, baseURL: apiBase ?? baseURL)
            XCTFail("Expected \(expected)")
        } catch let error as ArticleImageLoader.LoadError {
            XCTAssertEqual(error, expected)
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }
}

private let fixtureDate = "2026-11-23T01:00:00Z"

private func detailJSON(body: String = "正文", summaryOnly: Bool = false, images: [Any]? = nil,
                        translation: String? = nil, read: Bool = false, saved: Bool = false,
                        id: Int = 1) throws -> Data {
    var article: [String: Any] = [
        "id": id, "feed_id": 1, "feed_title": "测试资讯", "title": "阅读示例",
        "summary": "RSS 测试摘要", "sort_at": fixtureDate, "is_read": read,
        "saved_at": saved ? fixtureDate as Any : NSNull(),
        "body": body, "body_is_summary": summaryOnly,
    ]
    article["image_urls"] = images
    if let translation {
        article["translation"] = ["translated_content": translation, "translated_at": fixtureDate]
    }
    return try JSONSerialization.data(withJSONObject: article)
}

private func decodeDetail(_ data: Data) throws -> ArticleDetail {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(ArticleResponse.self, from: data).detail()
}

private struct ReaderFixture {
    let server: ReaderFixtureServer
    let baseURL: URL
    let cacheURL: URL
    let session: URLSession
    let modelBaseURL: URL
    let deviceTranslation: DeviceTranslationService

    func repository() -> ReaderRepository {
        ReaderRepository(baseURL: baseURL, cacheURL: cacheURL, session: session, deviceTranslation: deviceTranslation)
    }

    func configureModel(_ model: String = "fixture-chat", repository: ReaderRepository? = nil) async throws {
        _ = try await (repository ?? self.repository()).saveTranslationProfile(
            address: modelBaseURL.absoluteString, model: model, apiKey: "fixture-api-key"
        )
    }

    @MainActor
    func reader(repository: ReaderRepository? = nil) -> ArticleReaderModel {
        let article = Article(id: 1, feedID: 1, feedTitle: "测试资讯", title: "阅读示例", author: nil,
                              url: nil, summary: "", publishedAt: nil, sortAt: Date(), isRead: false, savedAt: nil)
        return ArticleReaderModel(article: article, repository: repository ?? self.repository())
    }
}

private final class MemoryTranslationCredentials: DeviceTranslationCredentialStore {
    private let stored = OSAllocatedUnfairLock(initialState: Optional<DeviceTranslationCredentials>.none)

    func load() -> DeviceTranslationCredentials? { stored.withLock { $0 } }
    func save(_ credentials: DeviceTranslationCredentials) { stored.withLock { $0 = credentials } }
    func remove() { stored.withLock { $0 = nil } }
}

private struct MockModelRequest: Decodable, Sendable {
    struct Message: Decodable, Sendable {
        let role: String
        let content: String
    }

    let model: String
    let messages: [Message]
    let translationOptions: [String: String]?
}

private struct MockReply: Sendable {
    let status: Int
    let body: Data
    var headers: [String: String] = [:]

    static func image(_ data: Data) -> MockReply {
        MockReply(status: 200, body: data, headers: ["Content-Type": "image/png"])
    }
}

private actor ReaderFixtureServer {
    private var detail: MockReply
    private var nextDetail: Data?
    private var modelReply = MockReply(status: 200, body: Data(
        #"{"choices":[{"finish_reason":"stop","message":{"content":"本机模型译文"}}]}"#.utf8))
    private var gates: [String: RequestGate] = [:]
    private(set) var getCount = 0
    private(set) var modelRequests: [MockModelRequest] = []

    init(detail: Data) { self.detail = MockReply(status: 200, body: detail) }

    func setDetail(_ data: Data) { detail = MockReply(status: 200, body: data) }
    func failDetail() {
        detail = MockReply(status: 503, body: Data(#"{"message":"服务暂时不可用"}"#.utf8))
    }

    func setTranslationFollowup(_ data: Data) { nextDetail = data }
    func setModelReply(_ reply: MockReply) { modelReply = reply }

    func delayNext(_ method: String) -> RequestGate {
        let gate = RequestGate()
        gates[method] = gate
        return gate
    }

    func response(to request: URLRequest) async throws -> MockReply {
        let method = request.httpMethod ?? "GET"
        let reply: MockReply
        switch method {
        case "GET":
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            getCount += 1
            if let value = request.url?.lastPathComponent, let id = Int(value), id != 1 {
                reply = MockReply(status: 200, body: try detailJSON(body: "文章 \(id) 的正文", id: id))
            } else {
                reply = detail
            }
        case "PATCH":
            reply = detail
        case "POST":
            XCTAssertTrue(request.url?.host?.hasSuffix(".model.reader.test") == true)
            XCTAssertEqual(request.url?.path, "/v1/chat/completions")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-api-key")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            modelRequests.append(try decoder.decode(MockModelRequest.self, from: requestBody(request)))
            if let nextDetail { setDetail(nextDetail) }
            reply = modelReply
        default:
            throw URLError(.unsupportedURL)
        }
        if let gate = gates.removeValue(forKey: method) { await gate.suspend() }
        return reply
    }

    private func requestBody(_ request: URLRequest) throws -> Data {
        if let body = request.httpBody { return body }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { throw URLError(.cannotDecodeContentData) }
            if count == 0 { return body }
            body.append(contentsOf: buffer.prefix(count))
        }
    }
}

private actor RequestGate {
    private(set) var arrived = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func suspend() async {
        arrived = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private func waitForRequest(_ gate: RequestGate) async {
    for _ in 0..<200 {
        if await gate.arrived { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("Mock request did not arrive")
}

private final class ReaderFixtureProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> MockReply
    private static let handlers = OSAllocatedUnfairLock(initialState: [String: Handler]())

    static func configuration(for host: String, _ handler: @escaping Handler) -> URLSessionConfiguration {
        handlers.withLock { $0[host] = handler }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReaderFixtureProtocol.self]
        return configuration
    }

    static func remove(_ host: String) {
        _ = handlers.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Task {
            do {
                let url = try XCTUnwrap(request.url)
                let handler = Self.handlers.withLock { $0[url.host ?? ""] }
                let reply = try await XCTUnwrap(handler)(request)
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: reply.status,
                                                            httpVersion: nil, headerFields: reply.headers))
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !reply.body.isEmpty { client?.urlProtocol(self, didLoad: reply.body) }
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {}
}
