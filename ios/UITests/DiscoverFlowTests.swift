import XCTest

final class DiscoverFlowTests: XCTestCase {
    @MainActor
    func testLiveCatalogSearchFiltersAndExistingHomeLinks() throws {
        continueAfterFailure = false
        let app = makeReaderApp()
        app.launch()

        XCTAssertTrue(app.navigationBars["首页"].waitForExistence(timeout: 8))
        let saved = app.tabBars.buttons["收藏"]
        XCTAssertTrue(saved.exists)
        saved.tap()
        XCTAssertTrue(app.navigationBars["收藏"].waitForExistence(timeout: 8))

        let discover = app.tabBars.buttons["发现"]
        XCTAssertTrue(discover.exists)
        discover.tap()
        XCTAssertTrue(app.navigationBars["发现"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Al Jazeera English"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "catalog-subscription-")
        ).firstMatch.exists)

        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Discover catalog"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        let names: Set<String> = [
            "Al Jazeera English", "Ars Technica", "BBC World", "MIT Technology Review", "NASA",
            "Nature", "ScienceDaily", "TechCrunch", "The Guardian World", "The Verge"
        ]
        var seen: Set<String> = []
        let list = app.descendants(matching: .any)["catalog-list"].firstMatch
        for attempt in 0...8 {
            seen.formUnion(names.filter { app.staticTexts[$0].exists })
            if seen == names || attempt == 8 { break }
            list.swipeUp()
        }
        XCTAssertEqual(seen, names)

        let world = app.buttons["catalog-category-World"]
        let technology = app.buttons["catalog-category-Technology"]
        let science = app.buttons["catalog-category-Science"]
        let all = app.buttons["catalog-category-全部"]
        world.tap()
        assertNames(["Al Jazeera English", "BBC World", "The Guardian World"], excluding: "NASA", in: app)
        technology.tap()
        assertNames(["Ars Technica", "MIT Technology Review", "TechCrunch", "The Verge"],
                    excluding: "BBC World", in: app)
        science.tap()
        assertNames(["NASA", "Nature", "ScienceDaily"], excluding: "TechCrunch", in: app)

        all.tap()
        let field = app.textFields["catalog-search"]
        field.tap()
        field.typeText("NASA\n")
        assertNames(["NASA"], excluding: "Nature", in: app)
        world.tap()
        XCTAssertTrue(app.staticTexts["未找到信息源"].waitForExistence(timeout: 8))
        XCTAssertEqual(field.value as? String, "NASA")
        science.tap()
        assertNames(["NASA"], excluding: "Nature", in: app)

        app.buttons["catalog-clear-search"].tap()
        technology.tap()
        field.tap()
        field.typeText("人工智能\n")
        assertNames(["MIT Technology Review", "TechCrunch", "The Verge"],
                    excluding: "Ars Technica", in: app)

        app.tabBars.buttons["首页"].tap()
        XCTAssertTrue(app.navigationBars["首页"].waitForExistence(timeout: 8))
    }

    @MainActor
    func testLiveAddAndCancelNASASubscription() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HOLYREAD_LIVE_DISCOVER_SUBSCRIPTION"] == "1")
        let environment = ProcessInfo.processInfo.environment
        let configuredEndpoint = try XCTUnwrap(environment["HOLYREAD_UI_BASE_URL"],
                                               "请指定用于写入验证的独立测试服务。")
        let usesFixture = environment["HOLYREAD_READER_MOCK_URL"].map {
            configuredEndpoint == $0 || configuredEndpoint.hasPrefix($0 + "/")
        } ?? false
        let endpoint = usesFixture ? configuredEndpoint + "/catalog-" + UUID().uuidString : configuredEndpoint
        continueAfterFailure = false
        let original = try await subscribedIDs(endpoint)
        let sources: [LiveCatalogFeed] = try await read("/api/v1/catalog/feeds?q=NASA", from: endpoint)
        let nasa = try XCTUnwrap(sources.first { $0.name == "NASA" })
        XCTAssertEqual(original.count, 2)
        XCTAssertFalse(original.contains(nasa.feedId))
        XCTAssertFalse(nasa.isSubscribed)

        let app = XCUIApplication()
        app.launchEnvironment["HOLYREAD_API_BASE_URL"] = endpoint
        app.launch()
        let catalogArticle = app.buttons["article-43"]
        if usesFixture {
            XCTAssertTrue(app.buttons["article-41"].waitForExistence(timeout: 8))
            XCTAssertFalse(catalogArticle.exists)
        }
        app.tabBars.buttons["发现"].tap()

        let search = app.textFields["catalog-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.tap()
        search.typeText("NASA\n")
        XCTAssertTrue(app.staticTexts["NASA"].waitForExistence(timeout: 8))
        let action = app.buttons["catalog-subscription-\(nasa.feedId)"]
        waitForLabel("添加", on: action)
        action.tap()
        waitForLabel("已添加", on: action)
        let during = try await subscribedIDs(endpoint)
        XCTAssertEqual(during, original.union([nasa.feedId]))

        if usesFixture {
            app.tabBars.buttons["首页"].tap()
            XCTAssertTrue(catalogArticle.waitForExistence(timeout: 8))
            app.buttons["未读"].firstMatch.tap()
            XCTAssertTrue(catalogArticle.waitForExistence(timeout: 8))
            app.tabBars.buttons["发现"].tap()
            waitForLabel("已添加", on: action)
        }

        action.tap()
        let confirmation = app.alerts["取消订阅？"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 8))
        confirmation.buttons["保留订阅"].tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 8))
        waitForLabel("已添加", on: action)
        let afterKeep = try await subscribedIDs(endpoint)
        XCTAssertEqual(afterKeep, during)

        app.tabBars.buttons["我的"].tap()
        app.buttons["我的订阅"].tap()
        let nasaSubscription = app.descendants(matching: .any)["subscription-\(nasa.feedId)"]
        XCTAssertTrue(nasaSubscription.waitForExistence(timeout: 8))
        app.tabBars.buttons["发现"].tap()
        waitForLabel("已添加", on: action)

        action.tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 8))
        confirmation.buttons["取消订阅"].tap()
        waitForLabel("添加", on: action)
        let afterRemoval = try await subscribedIDs(endpoint)
        XCTAssertEqual(afterRemoval, original)

        app.tabBars.buttons["我的"].tap()
        XCTAssertTrue(nasaSubscription.waitForNonExistence(timeout: 8))
        for id in original {
            XCTAssertTrue(app.descendants(matching: .any)["subscription-\(id)"].exists)
        }
        if usesFixture {
            app.tabBars.buttons["首页"].tap()
            XCTAssertTrue(app.buttons["article-41"].waitForExistence(timeout: 8))
            XCTAssertTrue(catalogArticle.waitForNonExistence(timeout: 8))
        }
    }

    @MainActor
    func testDiscoverShowsConnectionFailureAndRetry() {
        let app = XCUIApplication()
        app.launchEnvironment["HOLYREAD_API_BASE_URL"] = "http://127.0.0.1:1"
        app.launch()
        app.tabBars.buttons["发现"].tap()
        XCTAssertTrue(app.buttons["重试"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "无法连接到阅读服务")
        ).firstMatch.exists)
    }

    @MainActor
    private func assertNames(_ names: [String], excluding other: String, in app: XCUIApplication) {
        for name in names {
            XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout: 8), name)
        }
        XCTAssertTrue(app.staticTexts[other].waitForNonExistence(timeout: 8), other)
    }

    @MainActor
    private func waitForLabel(_ label: String, on button: XCUIElement) {
        XCTAssertTrue(button.waitForExistence(timeout: 8))
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == true AND label == %@", label), object: button
        )
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed)
    }

    private struct LiveSubscription: Decodable {
        let id: Int
    }

    private struct LiveCatalogFeed: Decodable {
        let feedId: Int
        let name: String
        let isSubscribed: Bool
    }

    @MainActor
    private func subscribedIDs(_ endpoint: String) async throws -> Set<Int> {
        let feeds: [LiveSubscription] = try await read("/api/v1/feeds", from: endpoint)
        return Set(feeds.map(\.id))
    }

    @MainActor
    private func read<Response: Decodable>(_ path: String, from endpoint: String) async throws -> Response {
        let request = URLRequest(url: URL(string: endpoint + path)!, timeoutInterval: 5)
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Response.self, from: data)
    }
}
