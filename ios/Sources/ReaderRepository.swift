import Foundation
import OSLog

private struct ReaderSnapshot: Codable {
    var subscriptions: [Subscription] = []
    var articles: [Int: Article] = [:]
    var details: [Int: ArticleDetail] = [:]
}

actor ReaderRepository {
    private let api: ReaderAPI
    private let cacheURL: URL
    private let logger = Logger(subsystem: "com.holyread.reader", category: "Cache")
    private var snapshot: ReaderSnapshot
    private var subscriptionVersion = 0
    private var appliedSubscriptionVersion = 0
    private var mutationVersion = 0
    private var articleVersions: [Int: Int] = [:]

    init(baseURL: URL = ReaderAPI.developmentURL, cacheURL: URL? = nil, session: URLSession? = nil) {
        api = ReaderAPI(baseURL: baseURL, session: session)
        let key = baseURL.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
            ?? "local"
        let cache = cacheURL ?? URL.cachesDirectory.appending(path: "Holyread").appending(path: "\(key).json")
        self.cacheURL = cache
        if let data = try? Data(contentsOf: cache),
           let saved = try? JSONDecoder().decode(ReaderSnapshot.self, from: data) {
            snapshot = saved
        } else {
            snapshot = ReaderSnapshot()
        }
    }

    func cachedSubscriptions() -> [Subscription] { snapshot.subscriptions }

    func cachedArticles(in stream: ArticleStream) -> [Article] {
        visibleArticles(snapshot.articles.values, in: stream).sorted(by: stream.isOrderedBefore)
    }

    func cachedDetail(id: Int) -> ArticleDetail? { snapshot.details[id] }

    func subscriptions() async throws -> [Subscription] {
        let requestedAt = nextSubscriptionVersion()
        let result: [FeedResponse] = try await api.get("feeds")
        guard requestedAt > appliedSubscriptionVersion else { return snapshot.subscriptions }
        appliedSubscriptionVersion = requestedAt
        snapshot.subscriptions = result.map(\.subscription)
        persist()
        return snapshot.subscriptions
    }

    func preview(url: String) async throws -> FeedPreview {
        let result: PreviewResponse = try await api.write("feeds/preview", body: ["url": url])
        return result.preview
    }

    func subscribe(url: String) async throws -> Subscription {
        let result: FeedResponse = try await api.write("feeds", body: ["url": url])
        appliedSubscriptionVersion = nextSubscriptionVersion()
        remember(result.subscription)
        return result.subscription
    }

    func unsubscribe(feedID: Int) async throws {
        try await api.delete("subscriptions/\(feedID)")
        appliedSubscriptionVersion = nextSubscriptionVersion()
        snapshot.subscriptions.removeAll { $0.id == feedID }
        persist()
    }

    func refresh(feedID: Int) async throws -> Subscription {
        let result: FeedResponse = try await api.write("feeds/\(feedID)/refresh")
        if let index = snapshot.subscriptions.firstIndex(where: { $0.id == feedID }) {
            snapshot.subscriptions[index] = result.subscription
            persist()
        }
        return result.subscription
    }

    func articles(in stream: ArticleStream, cursor: String? = nil) async throws -> ArticlePage {
        if stream.requiresSubscription && cursor == nil { _ = try await subscriptions() }
        var query = [URLQueryItem(name: "stream", value: stream.key)]
        if case .feed(let id) = stream {
            query.append(URLQueryItem(name: "feed_id", value: String(id)))
        }
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let before = mutationVersion
        let result: PageResponse = try await api.get("articles", query: query)
        let articles = result.items.map { response in
            remember(response.article, requestedAt: before)
        }
        persist()
        return ArticlePage(items: visibleArticles(articles, in: stream), nextCursor: result.nextCursor)
    }

    func detail(id: Int) async throws -> ArticleDetail {
        let before = mutationVersion
        let response: ArticleResponse = try await api.get("articles/\(id)")
        return remember(try response.detail(), requestedAt: before)
    }

    func update(id: Int, change: ArticleChange) async throws -> ArticleDetail {
        let body: [String: Bool] = switch change {
        case .saved(let value): ["is_saved": value]
        case .read(let value): ["is_read": value]
        }
        let response: ArticleResponse = try await api.write(
            "articles/\(id)/state", method: "PATCH", body: body
        )
        let detail = try response.detail()
        mutationVersion += 1
        articleVersions[id] = mutationVersion
        return remember(detail, requestedAt: mutationVersion)
    }

    func translate(id: Int) async throws -> ArticleTranslation {
        let translation = try await api.translate(id: id)
        if var detail = snapshot.details[id] {
            detail.translation = translation
            snapshot.details[id] = detail
            persist(keepingDetail: id)
        }
        return translation
    }

    private func nextSubscriptionVersion() -> Int {
        subscriptionVersion += 1
        return subscriptionVersion
    }

    private func remember(_ response: ArticleDetail, requestedAt version: Int) -> ArticleDetail {
        var detail = response
        let id = detail.article.id
        detail.article = remember(detail.article, requestedAt: version)
        if let prior = snapshot.details[id], prior.body == detail.body,
           prior.article.title == detail.article.title, detail.translation == nil {
            // A state request can have started before a translation finished.
            detail.translation = prior.translation
        }
        snapshot.details[id] = detail
        persist(keepingDetail: id)
        return detail
    }

    private func visibleArticles(_ articles: some Sequence<Article>, in stream: ArticleStream) -> [Article] {
        let subscribedIDs = Set(snapshot.subscriptions.map(\.id))
        return articles.filter { article in
            stream.includes(article) && (!stream.requiresSubscription || subscribedIDs.contains(article.feedID))
        }
    }

    private func remember(_ feed: Subscription) {
        snapshot.subscriptions.removeAll { $0.id == feed.id }
        snapshot.subscriptions.append(feed)
        snapshot.subscriptions.sort { $0.title.localizedCompare($1.title) == .orderedAscending }
        persist()
    }

    private func remember(_ article: Article, requestedAt version: Int) -> Article {
        var value = article
        if let latest = snapshot.articles[article.id], articleVersions[article.id, default: 0] > version {
            value.isRead = latest.isRead
            value.savedAt = latest.savedAt
        }
        snapshot.articles[value.id] = value
        if var detail = snapshot.details[value.id] {
            detail.article = value
            snapshot.details[value.id] = detail
        }
        return value
    }

    private func persist(keepingDetail activeID: Int? = nil) {
        let newest: ArticleStream = .all
        if snapshot.details.count > 40 {
            let oldest = snapshot.details.values
                .filter { $0.article.id != activeID }
                .sorted { newest.isOrderedBefore($0.article, $1.article) }
                .last
            if let oldest { snapshot.details.removeValue(forKey: oldest.article.id) }
        }

        if snapshot.articles.count > 250 {
            let ordered = snapshot.articles.values.sorted { lhs, rhs in
                if lhs.isSaved != rhs.isSaved { return lhs.isSaved }
                return newest.isOrderedBefore(lhs, rhs)
            }
            let retained = Set(ordered.prefix(250).map(\.id)).union(snapshot.details.keys)
            snapshot.articles = snapshot.articles.filter { retained.contains($0.key) }
            articleVersions = articleVersions.filter { retained.contains($0.key) }
        }

        do {
            try FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try JSONEncoder().encode(snapshot).write(to: cacheURL, options: .atomic)
        } catch {
            logger.warning("Could not save the offline cache.")
        }
    }
}
