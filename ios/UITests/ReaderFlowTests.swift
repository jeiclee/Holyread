import XCTest

final class ReaderFlowTests: XCTestCase {
    @MainActor
    func testPublicFeedReadingAndPersistedArticleState() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.buttons["add-subscription"].tap()
        let field = app.textFields["feed-url"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("https://feeds.bbci.co.uk/news/technology/rss.xml")
        app.buttons["preview-subscription"].tap()

        let confirm = app.buttons["confirm-subscription"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 22), app.debugDescription)
        confirm.tap()

        let rows = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier MATCHES %@", "article-[0-9]+")
        )
        let firstArticle = rows.firstMatch
        XCTAssertTrue(firstArticle.waitForExistence(timeout: 22), app.debugDescription)
        let identifier = firstArticle.identifier
        firstArticle.tap()

        let title = app.staticTexts["article-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 7))
        let articleTitle = title.label
        XCTAssertFalse(articleTitle.isEmpty)
        XCTAssertTrue(app.staticTexts["article-body"].waitForExistence(timeout: 7))

        let read = app.buttons["toggle-read"]
        let saved = app.buttons["toggle-saved"]
        if read.label == "标为未读" { tap(read, changesTo: "标为已读") }
        if saved.label == "取消收藏" { tap(saved, changesTo: "收藏文章") }
        tap(saved, changesTo: "取消收藏")
        tap(read, changesTo: "标为未读")

        app.terminate()
        app.launch()
        let savedList = app.descendants(matching: .any)["saved-articles"]
        XCTAssertTrue(savedList.waitForExistence(timeout: 5))
        savedList.tap()
        let savedArticle = app.descendants(matching: .any)[identifier]
        XCTAssertTrue(savedArticle.waitForExistence(timeout: 10), app.debugDescription)
        savedArticle.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.label, articleTitle)
        waitForLabel(saved, "取消收藏")
        waitForLabel(read, "标为未读")
        tap(read, changesTo: "标为已读")
        tap(saved, changesTo: "收藏文章")

        app.terminate()
        app.launch()
        savedList.tap()
        XCTAssertTrue(savedArticle.waitForNonExistence(timeout: 8))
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
