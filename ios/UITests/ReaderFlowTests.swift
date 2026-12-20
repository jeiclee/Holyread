import XCTest

final class ReaderFlowTests: XCTestCase {
    @MainActor
    func testMainTabsReadingAndSettings() {
        continueAfterFailure = false
        let app = makeReaderApp()
        app.launch()

        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(app.navigationBars["首页"].waitForExistence(timeout: 20))
        for title in ["首页", "发现", "收藏", "我的"] {
            XCTAssertTrue(tabs.buttons[title].exists, title)
        }
        let rows = app.buttons.matching(NSPredicate(format: "identifier MATCHES %@", "article-[0-9]+"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 24))
        let unread = app.buttons["未读"].firstMatch
        XCTAssertTrue(unread.isSelected)
        XCTAssertFalse(rows.matching(NSPredicate(format: "value == %@", "已读")).firstMatch.exists)
        app.buttons["全部"].firstMatch.tap()
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 24))
        let readRow = rows.matching(NSPredicate(format: "value == %@", "已读")).firstMatch
        let readIdentifier = readRow.exists ? readRow.identifier : nil
        unread.tap()
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 24))
        if let readIdentifier {
            XCTAssertTrue(app.buttons[readIdentifier].waitForNonExistence(timeout: 10))
        }
        app.buttons["全部"].firstMatch.tap()
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 24))
        attachScreenshot("首页文章", in: app)
        rows.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["article-title"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.buttons["toggle-read"].exists)
        XCTAssertTrue(app.buttons["toggle-saved"].exists)
        attachScreenshot("阅读详情", in: app)

        tabs.buttons["发现"].tap()
        XCTAssertTrue(app.navigationBars["发现"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.textFields["catalog-search"].exists)
        tabs.buttons["收藏"].tap()
        XCTAssertTrue(app.navigationBars["收藏"].waitForExistence(timeout: 12))
        tabs.buttons["我的"].tap()
        XCTAssertTrue(app.navigationBars["我的"].waitForExistence(timeout: 12))
        attachScreenshot("我的", in: app)

        for (title, expected) in [
            ("阅读设置", "跟随系统"),
            ("翻译设置", "简体中文"),
            ("语言设置", "简体中文"),
            ("关于 iHolyRead", "我去读")
        ] {
            app.buttons[title].tap()
            let bar = app.navigationBars[title]
            XCTAssertTrue(bar.waitForExistence(timeout: 10))
            if title == "阅读设置" {
                // SwiftUI exposes inline picker choices as buttons on iOS 27.
                for appearance in [expected, "浅色", "深色"] {
                    let option = app.buttons[appearance]
                    XCTAssertTrue(option.exists && option.isEnabled, appearance)
                }
            } else if title == "翻译设置" {
                assertSetting("目标语言", value: expected, in: app)
                assertSetting("翻译方式", value: "手动翻译", in: app)
            } else if title == "语言设置" {
                assertSetting("界面语言", value: expected, in: app)
            } else {
                XCTAssertTrue(app.staticTexts[expected].exists, title)
            }
            bar.buttons.firstMatch.tap()
        }

        app.buttons["我的订阅"].tap()
        XCTAssertTrue(app.navigationBars["我的订阅"].waitForExistence(timeout: 10))
        let feed = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "subscription-")).firstMatch
        XCTAssertTrue(feed.waitForExistence(timeout: 16))
        feed.tap()
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 16))
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        app.navigationBars["我的订阅"].buttons.firstMatch.tap()

        app.buttons["订阅源管理"].tap()
        XCTAssertTrue(app.navigationBars["订阅源管理"].waitForExistence(timeout: 10))
        app.buttons["add-subscription"].tap()
        XCTAssertTrue(app.textFields["feed-url"].waitForExistence(timeout: 10))
        app.buttons["取消"].tap()
        XCTAssertTrue(app.navigationBars["订阅源管理"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testPublicFeedReadingAndPersistedArticleState() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["HOLYREAD_UI_BASE_URL"] == nil,
                      "请指定用于写入验证的独立测试服务。")
        continueAfterFailure = false
        let modelURL = ProcessInfo.processInfo.environment["HOLYREAD_UI_MODEL_URL"]
        let usesMockTranslation = modelURL != nil
        let mockTranslation = "这是经 Mock 验证的译文。"
        let app = makeReaderApp()
        app.launch()
        if let modelURL {
            let url = try XCTUnwrap(URL(string: modelURL))
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.host, "127.0.0.1")
            XCTAssertNotNil(url.port)
            try configureMockModel(modelURL, in: app)
            app.terminate()
            app.launch()
        }
        app.buttons["add-subscription"].tap()
        let field = app.textFields["feed-url"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("https://feeds.bbci.co.uk/news/technology/rss.xml")
        app.buttons["preview-subscription"].tap()

        let confirm = app.buttons["confirm-subscription"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 22), app.debugDescription)
        confirm.tap()

        let refresh = app.buttons["refresh-empty-feed"]
        if refresh.waitForExistence(timeout: 8) { refresh.tap() }
        let rows = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier MATCHES %@", "article-[0-9]+")
        )
        let firstArticle = rows.firstMatch
        XCTAssertTrue(firstArticle.waitForExistence(timeout: 22), app.debugDescription)
        let identifier = firstArticle.identifier
        let articleID = try XCTUnwrap(identifier.split(separator: "-").last)
        let inlineFavorite = app.buttons["article-favorite-\(articleID)"]
        if inlineFavorite.label == "取消收藏" { tap(inlineFavorite, changesTo: "收藏文章") }
        tap(inlineFavorite, changesTo: "取消收藏")
        firstArticle.tap()

        let title = app.staticTexts["article-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 7))
        let articleTitle = title.label
        XCTAssertFalse(articleTitle.isEmpty)
        XCTAssertTrue(app.staticTexts["article-body"].waitForExistence(timeout: 7))

        if usesMockTranslation {
            let translate = app.buttons["translate-article"]
            let translated = app.staticTexts["translated-article-text"]
            XCTAssertTrue(translate.waitForExistence(timeout: 8))
            XCTAssertEqual(translate.label, "大模型翻译全文")
            XCTAssertFalse(translated.exists)
            translate.tap()
            XCTAssertTrue(translated.waitForExistence(timeout: 12))
            XCTAssertTrue(translated.label.contains(mockTranslation))
            let toggle = app.buttons["toggle-translation"]
            toggle.tap()
            XCTAssertTrue(app.staticTexts["article-body"].waitForExistence(timeout: 8))
            XCTAssertEqual(title.label, articleTitle)
            toggle.tap()
            XCTAssertTrue(translated.waitForExistence(timeout: 8))
        }

        let read = app.buttons["toggle-read"]
        let saved = app.buttons["toggle-saved"]
        if read.label == "标为未读" { tap(read, changesTo: "标为已读") }
        if saved.label == "取消收藏" { tap(saved, changesTo: "收藏文章") }
        tap(saved, changesTo: "取消收藏")
        tap(read, changesTo: "标为未读")

        app.terminate()
        app.launch()
        let savedList = app.tabBars.buttons["收藏"]
        XCTAssertTrue(savedList.waitForExistence(timeout: 5))
        savedList.tap()
        let savedArticle = app.descendants(matching: .any)[identifier]
        XCTAssertTrue(savedArticle.waitForExistence(timeout: 10), app.debugDescription)
        savedArticle.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        waitForLabel(saved, "取消收藏")
        waitForLabel(read, "标为未读")
        if usesMockTranslation {
            let translated = app.staticTexts["translated-article-text"]
            XCTAssertTrue(translated.waitForExistence(timeout: 8))
            XCTAssertTrue(translated.label.contains(mockTranslation))
            app.buttons["toggle-translation"].tap()
            XCTAssertTrue(app.staticTexts["article-body"].waitForExistence(timeout: 8))
        }
        XCTAssertEqual(title.label, articleTitle)
        tap(read, changesTo: "标为已读")
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        XCTAssertTrue(savedArticle.waitForExistence(timeout: 10))
        inlineFavorite.tap()
        XCTAssertTrue(savedArticle.waitForNonExistence(timeout: 10))

        app.terminate()
        app.launch()
        savedList.tap()
        XCTAssertTrue(savedArticle.waitForNonExistence(timeout: 8))
    }

    @MainActor
    func testDeviceTranslationRemainsReadableAfterRelaunchOffline() async throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["HOLYREAD_READER_MOCK_URL"] != nil && environment["HOLYREAD_UI_MODEL_URL"] != nil,
                          "请配置本机阅读与 HTTPS 模型模拟服务。")
        let readerBase = try XCTUnwrap(environment["HOLYREAD_READER_MOCK_URL"].flatMap(URL.init(string:)))
        let modelBase = try XCTUnwrap(environment["HOLYREAD_UI_MODEL_URL"].flatMap(URL.init(string:)))
        XCTAssertEqual(readerBase.scheme, "http")
        XCTAssertEqual(readerBase.host, "127.0.0.1")
        XCTAssertTrue(readerBase.port.map { $0 != 8000 } ?? false)
        XCTAssertEqual(modelBase.scheme, "https")
        XCTAssertEqual(modelBase.host, "127.0.0.1")
        XCTAssertNotNil(modelBase.port)

        let readerURL = readerBase.appending(path: "device-cache-\(UUID().uuidString)")
        let readerControls = readerURL.appending(path: "api/v1/test")
        let modelControls = modelBase.appending(path: "test")
        let translationRequests = modelControls.appending(path: "translation-requests")
        let app = XCUIApplication()
        app.launchEnvironment["HOLYREAD_API_BASE_URL"] = readerURL.absoluteString
        app.launch()
        try configureMockModel(modelBase.absoluteString, in: app)

        let saved = app.tabBars.buttons["收藏"]
        let article = app.buttons["article-41"]
        let original = app.staticTexts["article-body"]
        let translation = app.staticTexts["translated-article-text"]
        let switchText = app.buttons["toggle-translation"]
        saved.tap()
        XCTAssertTrue(article.waitForExistence(timeout: 12))
        article.tap()
        XCTAssertTrue(original.waitForExistence(timeout: 8))
        let originalText = original.label
        XCTAssertTrue(originalText.contains("正文第二段"))
        XCTAssertFalse(translation.exists)
        let beforeTranslation = try await fixtureResponse(translationRequests)
        XCTAssertEqual(try JSONDecoder().decode(Int.self, from: beforeTranslation), 0)
        app.buttons["translate-article"].tap()
        XCTAssertTrue(translation.waitForExistence(timeout: 12))
        let translatedText = translation.label
        XCTAssertTrue(translatedText.contains("这是经 Mock 验证的译文。"))

        for controls in [readerControls, modelControls] {
            _ = try await fixtureResponse(controls.appending(path: "disconnect"), method: "POST", status: 204)
        }
        app.terminate()
        app.launch()
        saved.tap()
        XCTAssertTrue(app.staticTexts["正在显示上次读取的内容"].waitForExistence(timeout: 12))
        XCTAssertTrue(article.waitForExistence(timeout: 8))
        article.tap()
        let retry = app.buttons["重试"]
        XCTAssertTrue(retry.waitForExistence(timeout: 12))
        XCTAssertEqual(translation.label, translatedText)
        switchText.tap()
        XCTAssertEqual(original.label, originalText)
        XCTAssertEqual(app.buttons["toggle-saved"].label, "取消收藏")

        for controls in [readerControls, modelControls] {
            _ = try await fixtureResponse(controls.appending(path: "reconnect"), method: "POST", status: 204)
        }
        retry.tap()
        XCTAssertTrue(app.buttons["check-article-update"].wait(for: \.isEnabled, toEqual: true, timeout: 12))
        XCTAssertTrue(retry.waitForNonExistence(timeout: 8))
        XCTAssertEqual(original.label, originalText)
        switchText.tap()
        XCTAssertEqual(translation.label, translatedText)
        let afterReconnection = try await fixtureResponse(translationRequests)
        XCTAssertEqual(try JSONDecoder().decode(Int.self, from: afterReconnection), 1)
    }

    @MainActor
    private func fixtureResponse(_ url: URL, method: String = "GET", status: Int = 200) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = method
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, status)
        return data
    }

    @MainActor
    private func configureMockModel(_ address: String, in app: XCUIApplication) throws {
        app.tabBars.buttons["我的"].tap()
        app.buttons["翻译设置"].tap()
        let endpoint = app.textFields["translation-api-address"]
        XCTAssertTrue(endpoint.waitForExistence(timeout: 8))
        let model = app.textFields["translation-model-name"]
        let feedback = app.staticTexts["translation-configuration-feedback"]
        if let savedAddress = endpoint.value as? String, !savedAddress.isEmpty, savedAddress != endpoint.placeholderValue {
            let previous = URL(string: savedAddress)
            try XCTSkipUnless(previous?.scheme == "https" && previous?.host == "127.0.0.1" && previous?.port != nil
                              && previous?.path == "/v1/chat/completions" && model.value as? String == "fixture-chat",
                              "请使用只配置本机模拟模型的隔离模拟器。")
            let remove = app.buttons["移除模型配置"]
            if !remove.isHittable { app.swipeUp() }
            remove.tap()
            app.buttons["移除配置"].tap()
            waitForLabel(feedback, "模型配置已移除。")
            if !endpoint.isHittable { app.swipeDown() }
        }
        endpoint.tap()
        endpoint.typeText(address)
        model.tap()
        model.typeText("fixture-chat")
        let key = app.secureTextFields["translation-api-key"]
        key.tap()
        key.typeText("fixture-api-key")
        app.buttons["save-translation-configuration"].tap()
        waitForLabel(feedback, "模型配置已保存。")
        XCTAssertFalse((key.value as? String)?.contains("fixture-api-key") ?? false)
    }

    @MainActor
    private func assertSetting(_ label: String, value: String, in app: XCUIApplication) {
        let combined = app.descendants(matching: .any).matching(NSPredicate(
            format: "(label == %@ AND value == %@) OR (label BEGINSWITH %@ AND label ENDSWITH %@)",
            label, value, label, value
        )).firstMatch
        XCTAssertTrue(combined.exists || (app.staticTexts[label].exists && app.staticTexts[value].exists),
                      "Expected \(label) to display \(value).\n\(app.debugDescription)")
    }

    @MainActor
    private func attachScreenshot(_ title: String, in app: XCUIApplication) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = title
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    private func tap(_ button: XCUIElement, changesTo newLabel: String) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"),
                                               object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed)
        button.tap()
        waitForLabel(button, newLabel)
    }

    @MainActor
    private func waitForLabel(_ element: XCUIElement, _ label: String) {
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label),
                                                 object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 8), .completed)
    }
}

@MainActor
func makeReaderApp() -> XCUIApplication {
    let app = XCUIApplication()
    if let url = ProcessInfo.processInfo.environment["HOLYREAD_UI_BASE_URL"] {
        app.launchEnvironment["HOLYREAD_API_BASE_URL"] = url
    }
    return app
}
