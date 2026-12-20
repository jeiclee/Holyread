import XCTest

final class FullTextReaderTests: XCTestCase {
    @MainActor
    func testManualHomeRefreshAndMarkAllReadUseServerResults() async throws {
        let app = try mockApp("m1")
        app.launch()
        let unread = app.buttons["未读"].firstMatch
        XCTAssertTrue(app.buttons["article-41"].waitForExistence(timeout: 12))
        XCTAssertTrue(unread.isSelected)
        XCTAssertFalse(app.buttons["article-40"].exists)
        XCTAssertFalse(app.buttons["article-44"].exists)
        let opened = try await activity(in: app)
        XCTAssertEqual(opened.refreshRequests, 0)

        let refreshButton = app.buttons["refresh-subscriptions"]
        refreshButton.tap()
        let progress = app.descendants(matching: .any)["subscription-refresh-progress"].firstMatch
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        let result = app.staticTexts["subscription-refresh-result"]
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        XCTAssertTrue(result.label.contains("新增 1 篇"))
        XCTAssertTrue(result.label.contains("1/2 个来源成功"))
        let failedSource = app.staticTexts["refresh-failed-source-2"]
        XCTAssertTrue(failedSource.exists)
        XCTAssertTrue(failedSource.label.contains("测试订阅 2"))
        XCTAssertTrue(app.buttons["article-44"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.staticTexts.matching(identifier: "article-day").count, 2)

        app.buttons["全部"].firstMatch.tap()
        XCTAssertTrue(app.buttons["article-40"].waitForExistence(timeout: 8))
        app.buttons["mark-all-read"].tap()
        let scope = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "已退订来源"))
            .firstMatch
        XCTAssertTrue(scope.exists)
        XCTAssertTrue(scope.label.contains("全部现有未读文章"))
        XCTAssertTrue(scope.label.contains("未加载的文章"))
        app.buttons["标记全部为已读"].tap()
        let receipt = app.staticTexts["mark-all-read-result"]
        XCTAssertTrue(receipt.waitForExistence(timeout: 8))
        XCTAssertTrue(receipt.label.contains("3 篇"))
        XCTAssertTrue(unread.isSelected)
        XCTAssertTrue(app.buttons["article-44"].waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["没有未读文章"].waitForExistence(timeout: 8))
        app.buttons["查看全部"].tap()
        XCTAssertTrue(app.buttons["article-44"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["article-40"].exists)
        app.tabBars.buttons["收藏"].tap()
        openArticle(in: app)
        XCTAssertEqual(app.buttons["toggle-saved"].label, "取消收藏")
        XCTAssertEqual(app.buttons["toggle-read"].label, "标为未读")
        let translation = app.staticTexts["translated-article-text"]
        XCTAssertTrue(translation.waitForExistence(timeout: 8))
        XCTAssertTrue(translation.label.contains("预先缓存的简体中文译文"))
        app.buttons["toggle-translation"].tap()
        XCTAssertTrue(app.staticTexts["article-body"].label.contains("正文第二段"))
        XCTAssertTrue(app.buttons["article-image-1"].waitForExistence(timeout: 8))
        let completed = try await activity(in: app)
        XCTAssertEqual(completed.refreshRequests, 1,
                       "使用全部、未读、查看全部和收藏只应读取已有文章。")
    }

    @MainActor
    func testHomePullDownRefreshUsesSameSubscriptionFlowAsToolbar() async throws {
        let app = try mockApp("m1-pull")
        app.launch()
        let firstArticle = app.buttons["article-41"]
        XCTAssertTrue(firstArticle.waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["article-44"].exists)
        pullDown(from: firstArticle)

        let result = app.staticTexts["subscription-refresh-result"]
        XCTAssertTrue(result.waitForExistence(timeout: 12), "下拉应启动订阅刷新并显示服务端结果。")
        XCTAssertTrue(result.label.contains("新增 1 篇"))
        XCTAssertTrue(app.buttons["article-44"].waitForExistence(timeout: 8))
        let afterPull = try await activity(in: app)
        XCTAssertEqual(afterPull.refreshRequests, 1)

        let refreshButton = app.buttons["refresh-subscriptions"]
        XCTAssertTrue(refreshButton.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        refreshButton.tap()
        let secondResult = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "新增 0 篇"), object: result
        )
        XCTAssertEqual(XCTWaiter.wait(for: [secondResult], timeout: 12), .completed,
                       "按钮应启动同一种订阅刷新并显示服务端返回的零新增结果。")
        let afterButton = try await activity(in: app)
        XCTAssertEqual(afterButton.refreshRequests, 2)

        XCTAssertTrue(refreshButton.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        pullDown(from: app.buttons["article-44"])
        let progress = app.descendants(matching: .any)["subscription-refresh-progress"].firstMatch
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        let whileRefreshing = try await activity(in: app)
        XCTAssertEqual(whileRefreshing.refreshRequests, 3)
        _ = try await mockResponse("test/resume-refresh", in: app, method: "POST", status: 204)
        XCTAssertTrue(result.waitForExistence(timeout: 12))
        XCTAssertTrue(result.label.contains("新增 0 篇"))
        let afterSecondPull = try await activity(in: app)
        XCTAssertEqual(afterSecondPull.refreshRequests, 3)
    }

    @MainActor
    func testHistoricalSummaryFetchRequiresExplicitFullTextAction() async throws {
        let app = try mockApp("explicit")
        app.launch()
        openArticle(in: app)
        let summary = app.staticTexts["article-rss-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 8))
        let opened = try await activity(in: app)
        XCTAssertGreaterThan(opened.detailRequests, 0)
        XCTAssertEqual(opened.fullTextRequests, 0)

        let fetch = app.buttons["fetch-article-full-text"]
        app.buttons["check-article-update"].tap()
        XCTAssertTrue(fetch.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        let checked = try await activity(in: app)
        XCTAssertGreaterThan(checked.detailRequests, opened.detailRequests)
        XCTAssertEqual(checked.fullTextRequests, 0)
        XCTAssertTrue(summary.exists)
        XCTAssertTrue(fetch.isHittable)

        fetch.tap()
        let working = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", "正在获取全文…")
        ).firstMatch
        XCTAssertTrue(working.waitForExistence(timeout: 5))
        XCTAssertTrue(summary.exists)
        XCTAssertTrue(summary.waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["article-body"].label.contains("更新后的全文"))
        XCTAssertTrue(app.buttons["article-image-1"].waitForExistence(timeout: 8))
        XCTAssertFalse(fetch.exists)
        XCTAssertEqual(app.buttons["toggle-saved"].label, "取消收藏")

        app.terminate()
        app.launch()
        openArticle(in: app)
        XCTAssertTrue(app.staticTexts["article-body"].label.contains("更新后的全文"))
        XCTAssertFalse(fetch.exists)
        let reopened = try await activity(in: app)
        XCTAssertEqual(reopened.fullTextRequests, 1)
    }

    @MainActor
    func testHistoricalFullTextFailureKeepsOriginalSummary() async throws {
        let app = try mockApp("explicit-failure")
        app.launch()
        openArticle(in: app)
        let summary = app.staticTexts["article-rss-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 8))
        let body = app.staticTexts["article-body"]
        let original = body.label
        let fetch = app.buttons["fetch-article-full-text"]
        fetch.tap()
        let failure = app.staticTexts["article-full-text-status"]
        XCTAssertTrue(failure.waitForExistence(timeout: 12))
        XCTAssertEqual(failure.label, "未能获取全文，可继续阅读已有内容。")
        XCTAssertTrue(summary.exists)
        XCTAssertEqual(body.label, original)
        XCTAssertTrue(fetch.isEnabled)
        let requests = try await activity(in: app)
        XCTAssertEqual(requests.fullTextRequests, 1)
    }

    @MainActor
    func testSavedArticleAndTranslationRemainReadableAfterRelaunchOffline() async throws {
        let app = try mockApp("offline")
        app.launch()
        let saved = app.tabBars.buttons["收藏"]
        saved.tap()
        openArticle(in: app)
        let translation = app.staticTexts["translated-article-text"]
        XCTAssertTrue(translation.waitForExistence(timeout: 8))
        let cachedTranslation = translation.label

        _ = try await mockResponse("test/disconnect", in: app, method: "POST", status: 204)
        app.terminate()
        app.launch()
        saved.tap()
        XCTAssertTrue(app.staticTexts["正在显示上次读取的内容"].waitForExistence(timeout: 12))
        openArticle(in: app)
        XCTAssertTrue(app.buttons["重试"].waitForExistence(timeout: 12))
        XCTAssertEqual(translation.label, cachedTranslation)
        app.buttons["toggle-translation"].tap()
        XCTAssertTrue(app.staticTexts["article-body"].label.contains("正文第二段"))
        XCTAssertEqual(app.buttons["toggle-saved"].label, "取消收藏")
    }

    @MainActor
    func testHomeRefreshUpdatesSummaryAndSupportsImagePreview() throws {
        let app = try mockApp("upgrade")
        app.launch()
        openArticle(in: app)
        XCTAssertTrue(app.staticTexts["article-rss-summary"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["configure-translation"].exists)

        app.buttons["check-article-update"].tap()
        XCTAssertTrue(app.staticTexts["article-rss-summary"].waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["article-body"].label.contains("更新后的全文"))

        let picture = app.buttons["article-image-1"]
        let scroll = app.scrollViews["article-reader-scroll"]
        for _ in 0..<5 where !picture.isHittable { scroll.swipeUp() }
        XCTAssertTrue(picture.isHittable)
        picture.tap()

        let viewer = app.descendants(matching: .any)["article-image-fullscreen"].firstMatch
        XCTAssertTrue(viewer.waitForExistence(timeout: 8))
        viewer.pinch(withScale: 2, velocity: 1)
        app.buttons["close-article-image"].tap()
        XCTAssertTrue(viewer.waitForNonExistence(timeout: 8))
        let failed = app.descendants(matching: .any)["article-image-failed-2"].firstMatch
        XCTAssertTrue(failed.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["article-image-1"].exists)
    }

    @MainActor
    func testSavedLongArticleSupportsTranslationScrollingAndLargeDarkAppearance() throws {
        let app = try mockApp("long")
        app.launchArguments += ["-readerAppearance", "dark",
                                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]
        app.launch()
        app.tabBars.buttons["收藏"].tap()
        XCTAssertTrue(app.navigationBars["收藏"].waitForExistence(timeout: 8))
        openArticle(in: app)

        let title = app.staticTexts["article-title"]
        XCTAssertEqual(title.label, "长文章译文")
        XCTAssertGreaterThan(title.frame.height, 32)
        XCTAssertTrue(app.staticTexts["translated-article-text"].exists)
        app.buttons["toggle-translation"].tap()
        XCTAssertTrue(app.staticTexts["article-body"].exists)
        XCTAssertEqual(title.label, "长文阅读")

        let progress = app.descendants(matching: .any)["article-reading-progress"].firstMatch
        XCTAssertTrue(progress.waitForExistence(timeout: 8))
        let previous = try XCTUnwrap(progress.value as? String)
        let readLabel = app.buttons["toggle-read"].label
        let favoriteLabel = app.buttons["toggle-saved"].label
        app.scrollViews["article-reader-scroll"].swipeUp()
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", previous),
                                                object: progress)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 6), .completed)
        XCTAssertEqual(app.buttons["toggle-read"].label, readLabel)
        XCTAssertEqual(app.buttons["toggle-saved"].label, favoriteLabel)
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "大字号深色阅读"
        capture.lifetime = .keepAlways
        add(capture)
    }

    @MainActor
    func testShowsSummaryTranslationAndOriginalSummary() throws {
        let app = try mockApp("summary")
        app.launch()
        openArticle(in: app)
        XCTAssertTrue(app.staticTexts["summary-translation"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["translated-article-text"].exists)
        app.buttons["toggle-translation"].tap()
        XCTAssertTrue(app.staticTexts["article-body"].exists)
        XCTAssertTrue(app.staticTexts["article-rss-summary"].exists)
        XCTAssertFalse(app.staticTexts["summary-translation"].exists)
    }

    @MainActor
    func testWhitespaceBodyHidesTranslationAndProgress() throws {
        let app = try mockApp("empty")
        app.launch()
        openArticle(in: app)
        XCTAssertTrue(app.staticTexts["article-empty-body"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["translate-article"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["article-reading-progress"].exists)
    }

    @MainActor
    func testRefreshFailureKeepsSummaryVisible() throws {
        let app = try mockApp("failure")
        app.launch()
        openArticle(in: app)
        XCTAssertTrue(app.staticTexts["article-rss-summary"].waitForExistence(timeout: 8))
        let body = app.staticTexts["article-body"].label
        app.buttons["check-article-update"].tap()
        XCTAssertTrue(app.buttons["重试"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "可能不是最新版本"))
            .firstMatch.exists)
        XCTAssertEqual(app.staticTexts["article-body"].label, body)
    }

    @MainActor
    private func mockApp(_ scenario: String) throws -> XCUIApplication {
        continueAfterFailure = false
        let setting = ProcessInfo.processInfo.environment["HOLYREAD_READER_MOCK_URL"]
        try XCTSkipIf(setting == nil, "请启动 ios/UITests/Fixtures/reader_mock.py 并配置测试地址。")
        let base = try XCTUnwrap(setting.flatMap(URL.init(string:)))
        XCTAssertEqual(base.scheme, "http")
        XCTAssertEqual(base.host, "127.0.0.1")
        XCTAssertTrue(base.port.map { $0 != 8000 } ?? false)
        let app = XCUIApplication()
        app.launchEnvironment["HOLYREAD_API_BASE_URL"] = base.appending(path: scenario + "-" + UUID().uuidString)
            .absoluteString
        return app
    }

    private struct FixtureActivity: Decodable {
        let detailRequests: Int
        let fullTextRequests: Int
        let refreshRequests: Int
    }

    @MainActor
    private func activity(in app: XCUIApplication) async throws -> FixtureActivity {
        let data = try await mockResponse("test/activity", in: app)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FixtureActivity.self, from: data)
    }

    @MainActor
    private func mockResponse(_ path: String, in app: XCUIApplication,
                              method: String = "GET", status: Int = 200) async throws -> Data {
        let base = try XCTUnwrap(app.launchEnvironment["HOLYREAD_API_BASE_URL"].flatMap(URL.init(string:)))
        var request = URLRequest(url: base.appending(path: "api/v1/\(path)"), timeoutInterval: 5)
        request.httpMethod = method
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, status)
        return data
    }

    @MainActor
    private func pullDown(from article: XCUIElement) {
        XCTAssertTrue(article.isHittable)
        let start = article.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 300)),
                    withVelocity: .slow, thenHoldForDuration: 0.5)
    }

    @MainActor
    private func openArticle(in app: XCUIApplication) {
        let row = app.buttons["article-41"]
        XCTAssertTrue(row.waitForExistence(timeout: 16))
        row.tap()
        XCTAssertTrue(app.staticTexts["article-title"].waitForExistence(timeout: 8))
    }
}
