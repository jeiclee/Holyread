import Foundation
import os
import XCTest
@testable import Holyread

@MainActor
final class SubscriptionCacheTests: XCTestCase {
    func testConfirmedUnsubscribePersistsAndKeepsSavedArticleOffline() async throws {
        let fixture = try makeFixture()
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
        let fixture = try makeFixture()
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

    func testOlderSubscriptionResponseCannotRestoreCancelledFeed() async throws {
        let fixture = try makeFixture()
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
        let fixture = try makeFixture()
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
        let fixture = try makeFixture()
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

    private func makeFixture() throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let host = "\(UUID().uuidString.lowercased()).example.test"
        let server = MockServer()
        StubProtocol.servers.withLock { $0[host] = server }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: configuration)
        addTeardownBlock {
            session.invalidateAndCancel()
            _ = StubProtocol.servers.withLock { $0.removeValue(forKey: host) }
            try FileManager.default.removeItem(at: directory)
        }
        return Fixture(server: server, baseURL: URL(string: "https://\(host)")!,
                       cacheURL: directory.appending(path: "reader.json"), session: session)
    }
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
    private let date = "2026-11-20T09:00:00Z"
    private var feedIDs = [1, 2]
    private var offline = false
    private var deletionRejected = false
    private var gate: ResponseGate?

    func goOffline() { offline = true }
    func rejectDeletion() { deletionRejected = true }
    func holdNextFeedList(with gate: ResponseGate) { self.gate = gate }
    func removeSubscription(_ feedID: Int) { feedIDs.removeAll { $0 == feedID } }

    func response(to request: URLRequest) async throws -> (status: Int, body: Data) {
        if offline { throw URLError(.notConnectedToInternet) }
        let url = try XCTUnwrap(request.url)
        switch (request.httpMethod, url.path) {
        case ("GET", "/api/v1/feeds"):
            let body = try JSONSerialization.data(withJSONObject: feedIDs.map(feed))
            if let gate {
                self.gate = nil
                await gate.hold()
            }
            return (200, body)
        case ("DELETE", "/api/v1/subscriptions/1"):
            if deletionRejected { return (503, Data(#"{"message":"服务暂不可用，请稍后重试。"}"#.utf8)) }
            removeSubscription(1)
            return (204, Data())
        case ("POST", "/api/v1/feeds/1/refresh"):
            return (200, try JSONSerialization.data(withJSONObject: feed(1)))
        case ("GET", "/api/v1/articles"):
            let stream = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "stream" })?.value
            let subscribed = [21, 12, 11].filter { feedIDs.contains($0 / 10) }
            let ids = switch stream {
            case "all": subscribed
            case "unread": subscribed.filter { $0 != 12 }
            case "saved": [11]
            default: throw URLError(.unsupportedURL)
            }
            return (200, try JSONSerialization.data(withJSONObject: ["items": ids.map(article)]))
        case ("GET", "/api/v1/articles/11"):
            var detail = article(11)
            detail["body"] = "Original article body"
            detail["body_is_summary"] = false
            detail["translation"] = ["translated_content": "原有译文", "translated_at": date]
            return (200, try JSONSerialization.data(withJSONObject: detail))
        default:
            throw URLError(.unsupportedURL)
        }
    }

    private func feed(_ id: Int) -> [String: Any] {
        ["id": id, "url": "https://example.test/\(id).xml", "title": "Feed \(id)",
         "description": "", "fetched_at": date]
    }

    private func article(_ id: Int) -> [String: Any] {
        ["id": id, "feed_id": id / 10, "feed_title": "Feed \(id / 10)",
         "title": "Article \(id)", "summary": "", "sort_at": date,
         "is_read": id == 12, "saved_at": id == 11 ? date as Any : NSNull()]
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
