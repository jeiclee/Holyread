import Foundation
import OSLog

private struct ReaderSnapshot: Codable {
    var subscriptions: [Subscription] = []
    var articles: [Int: Article] = [:]
    var details: [Int: ArticleDetail] = [:]
    var pendingRefreshID: UUID?
    var pendingReadID: UUID?
    var unverifiedReadIDs: Set<Int>?
}

actor ReaderRepository {
    private struct DetailRequests {
        var latest = 0
        var accepted = 0
        var count = 0
    }

    private let api: ReaderAPI
    private let deviceTranslation: DeviceTranslationService
    private let cacheURL: URL
    private let logger = Logger(subsystem: "com.holyread.reader", category: "Cache")
    private var snapshot: ReaderSnapshot
    private var subscriptionVersion = 0
    private var appliedSubscriptionVersion = 0
    private var subscriptionChangeVersions: [Int: Int] = [:]
    private var mutationVersion = 0
    private var readGeneration = 0
    private var articleVersions: [Int: Int] = [:]
    private var detailClock = 0
    private var detailRequests: [Int: DetailRequests] = [:]
    private var translationSettingsRevision = 0
    private var translatingArticleIDs: Set<Int> = []

    nonisolated var baseURL: URL { api.baseURL }

    init(baseURL: URL = ReaderAPI.defaultBaseURL, cacheURL: URL? = nil, session: URLSession? = nil,
         deviceTranslation: DeviceTranslationService = DeviceTranslationService()) {
        api = ReaderAPI(baseURL: baseURL, session: session)
        self.deviceTranslation = deviceTranslation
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
        visibleArticles(snapshot.articles.values, in: stream)
            .filter { stream != .unread || snapshot.unverifiedReadIDs?.contains($0.id) != true }
            .sorted(by: stream.isOrderedBefore)
    }

    func cachedDetail(id: Int) -> ArticleDetail? { snapshot.details[id] }

    func catalogFeeds(
        query: String? = nil, category: String? = nil, limit: Int = 30, offset: Int = 0
    ) async throws -> [CatalogFeed] {
        let requestedAt = subscriptionVersion
        let feeds = try await api.catalogFeeds(query: query, category: category, limit: limit,
                                               offset: offset)
        return applyingConfirmedSubscriptionChanges(to: feeds.map(\.feed), after: requestedAt)
    }

    func applyingConfirmedSubscriptionChanges(to feeds: [CatalogFeed], after version: Int = 0) -> [CatalogFeed] {
        let subscribedIDs = Set(snapshot.subscriptions.map(\.id))
        return feeds.map { current in
            guard subscriptionChangeVersions[current.id, default: 0] > version else { return current }
            var feed = current
            feed.isSubscribed = subscribedIDs.contains(feed.id)
            return feed
        }
    }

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
        return confirmSubscription(result.subscription)
    }

    func subscribe(feedID: Int) async throws -> Subscription {
        let result: FeedResponse = try await api.write("subscriptions/\(feedID)", method: "PUT")
        guard result.id == feedID else { throw ReaderError.malformedResponse }
        return confirmSubscription(result.subscription)
    }

    func unsubscribe(feedID: Int) async throws {
        try await api.delete("subscriptions/\(feedID)")
        recordSubscriptionChange(feedID: feedID)
        snapshot.subscriptions.removeAll { $0.id == feedID }
        persist()
    }

    func refresh(feedID: Int) async throws -> Subscription {
        let result: FeedResponse = try await api.write("feeds/\(feedID)/refresh")
        guard result.id == feedID else { throw ReaderError.malformedResponse }
        if let index = snapshot.subscriptions.firstIndex(where: { $0.id == feedID }) {
            snapshot.subscriptions[index] = result.subscription
            persist()
        }
        return result.subscription
    }

    func pendingHomeActions() -> (refresh: Bool, markRead: Bool) {
        (snapshot.pendingRefreshID != nil, snapshot.pendingReadID != nil)
    }

    func startSubscriptionRefresh() async throws -> SubscriptionRefreshBatch {
        let id = snapshot.pendingRefreshID ?? UUID()
        snapshot.pendingRefreshID = id
        persist()
        let batch: SubscriptionRefreshBatch = try await api.write(
            "feeds/refresh", body: ["operation_id": id.uuidString.lowercased()]
        )
        return acceptRefresh(batch, requestedID: id)
    }

    func subscriptionRefreshProgress() async throws -> SubscriptionRefreshBatch? {
        guard let id = snapshot.pendingRefreshID else { return nil }
        let batch: SubscriptionRefreshBatch = try await api.get("feeds/refresh/\(id.uuidString.lowercased())")
        // A concurrent refresh request may be recorded as an alias of the active batch.
        return acceptRefresh(batch, requestedID: id)
    }

    private func acceptRefresh(_ batch: SubscriptionRefreshBatch, requestedID: UUID) -> SubscriptionRefreshBatch {
        let next = batch.status.isFinished ? nil : batch.id
        if snapshot.pendingRefreshID == requestedID && snapshot.pendingRefreshID != next {
            snapshot.pendingRefreshID = next
            persist()
        }
        return batch
    }

    func markAllRead() async throws -> MarkAllReadReceipt {
        let id = snapshot.pendingReadID ?? UUID()
        snapshot.pendingReadID = id
        persist()
        let receipt: MarkAllReadReceipt = try await api.write(
            "articles/mark-all-read", body: ["operation_id": id.uuidString.lowercased()]
        )
        return try acceptReadReceipt(receipt, requestedID: id)
    }

    func markAllReadReceipt() async throws -> MarkAllReadReceipt? {
        guard let id = snapshot.pendingReadID else { return nil }
        let receipt: MarkAllReadReceipt = try await api.get("articles/mark-all-read/\(id.uuidString.lowercased())")
        return try acceptReadReceipt(receipt, requestedID: id)
    }

    private func acceptReadReceipt(_ receipt: MarkAllReadReceipt, requestedID: UUID) throws -> MarkAllReadReceipt {
        guard receipt.operationId == requestedID else { throw ReaderError.malformedResponse }
        if snapshot.pendingReadID == requestedID {
            readGeneration += 1
            snapshot.pendingReadID = nil
            // The receipt is a count. Item states, including later arrivals, must be read back.
            snapshot.unverifiedReadIDs = Set(snapshot.articles.keys).union(snapshot.details.keys)
            persist()
        }
        return receipt
    }

    func requestFullText(id: Int) async throws -> FullTextProgress {
        let progress: FullTextProgress = try await api.write("articles/\(id)/full-text")
        guard progress.articleId == id else { throw ReaderError.malformedResponse }
        return progress
    }

    func fullTextProgress(id: Int) async throws -> FullTextProgress? {
        do {
            let progress: FullTextProgress = try await api.get("articles/\(id)/full-text")
            guard progress.articleId == id else { throw ReaderError.malformedResponse }
            return progress
        } catch ReaderError.resourceMissing {
            return nil
        }
    }

    func articles(in stream: ArticleStream, cursor: String? = nil) async throws -> ArticlePage {
        if stream.requiresSubscription && cursor == nil { _ = try await subscriptions() }
        var query = [URLQueryItem(name: "stream", value: stream.key)]
        if case .feed(let id) = stream {
            query.append(URLQueryItem(name: "feed_id", value: String(id)))
        }
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let before = mutationVersion
        let generation = readGeneration
        let result: PageResponse = try await api.get("articles", query: query)
        guard generation == readGeneration else { throw CancellationError() }
        let articles = result.items.map { response in
            remember(response.article, requestedAt: before)
        }
        persist()
        return ArticlePage(items: visibleArticles(articles, in: stream), nextCursor: result.nextCursor)
    }

    func detail(id: Int) async throws -> ArticleDetail {
        try Task.checkCancellation()
        let request = beginDetailRequest(id: id)
        defer { endDetailRequest(id: id) }
        let before = mutationVersion
        let generation = readGeneration
        let response: ArticleResponse = try await api.get("articles/\(id)")
        try Task.checkCancellation()
        guard response.id == id else { throw ReaderError.malformedResponse }
        guard generation == readGeneration else { throw CancellationError() }
        guard detailRequests[id]?.latest == request else {
            if let accepted = detailRequests[id]?.accepted, accepted > request,
               let current = snapshot.details[id] {
                return current
            }
            throw CancellationError()
        }
        return applyDetail(try response.detail(), request: request, requestedAt: before)
    }

    func update(id: Int, change: ArticleChange) async throws -> (article: Article, detail: ArticleDetail?) {
        try Task.checkCancellation()
        let request = beginDetailRequest(id: id)
        defer { endDetailRequest(id: id) }
        let before = mutationVersion
        let generation = readGeneration
        let body: [String: Bool] = switch change {
        case .saved(let value): ["is_saved": value]
        case .read(let value): ["is_read": value]
        }
        let response: ArticleResponse = try await api.write(
            "articles/\(id)/state", method: "PATCH", body: body
        )
        try Task.checkCancellation()
        guard response.id == id else { throw ReaderError.malformedResponse }
        if generation != readGeneration {
            let fresh = try await detail(id: id)
            return (fresh.article, fresh)
        }
        var detail = try response.detail()
        if let latest = snapshot.articles[id], articleVersions[id, default: 0] > before {
            switch change {
            case .read: detail.article.savedAt = latest.savedAt
            case .saved: detail.article.isRead = latest.isRead
            }
        }
        mutationVersion += 1
        articleVersions[id] = mutationVersion
        if detailRequests[id]?.latest == request {
            if let prior = snapshot.details[id], prior.contentVersion == detail.contentVersion,
               detail.translation == nil {
                // A state request can have started before a translation finished.
                detail.translation = prior.translation
            }
            let applied = applyDetail(detail, request: request, requestedAt: mutationVersion)
            return (applied.article, applied)
        }

        // The server confirmed the state edit, but this response is obsolete as article content.
        var article = snapshot.articles[id] ?? detail.article
        switch change {
        case .read: article.isRead = detail.article.isRead
        case .saved: article.savedAt = detail.article.savedAt
        }
        article = remember(article, requestedAt: mutationVersion)
        persist()
        return (article, snapshot.details[id])
    }

    func translationProfile() throws -> TranslationProfile? {
        try deviceTranslation.credentials()?.profile
    }

    func saveTranslationProfile(address: String, model: String, apiKey: String) throws -> TranslationProfile {
        let profile = try deviceTranslation.save(address: address, model: model, apiKey: apiKey)
        translationSettingsRevision += 1
        return profile
    }

    func removeTranslationProfile() throws {
        try deviceTranslation.remove()
        translationSettingsRevision += 1
    }

    func translate(id: Int, source: ArticleDetail.ContentVersion) async throws
        -> (detail: ArticleDetail, sourceChanged: Bool) {
        try Task.checkCancellation()
        guard let initial = snapshot.details[id] else { throw ReaderError.articleUpdated }
        guard initial.contentVersion == source else { return (initial, true) }
        guard let credentials = try deviceTranslation.credentials() else { throw DeviceTranslationError.notConfigured }
        let profileIdentifier = credentials.profile.cacheIdentifier
        if initial.deviceTranslation?.profileIdentifier == profileIdentifier { return (initial, false) }
        guard translatingArticleIDs.insert(id).inserted else { throw DeviceTranslationError.inProgress }
        defer { translatingArticleIDs.remove(id) }

        let settings = translationSettingsRevision
        let translated = try await deviceTranslation.translate(source, using: credentials)
        guard settings == translationSettingsRevision else { throw DeviceTranslationError.settingsChanged }
        // A detail refresh can reveal a newer body. The matching cached body remains usable offline.
        if snapshot.details[id]?.contentVersion == source { _ = try? await detail(id: id) }
        try Task.checkCancellation()
        guard settings == translationSettingsRevision else { throw DeviceTranslationError.settingsChanged }
        guard var current = snapshot.details[id] else { throw ReaderError.articleUpdated }
        guard current.contentVersion == source else { return (current, true) }
        current.deviceTranslation = DeviceArticleTranslation(profileIdentifier: profileIdentifier,
                                                            model: credentials.profile.model, translation: translated)
        current.repositoryRevision = nextDetailRevision()
        snapshot.details[id] = current
        persist(keepingDetail: id)
        return (current, false)
    }

    private func nextSubscriptionVersion() -> Int {
        subscriptionVersion += 1
        return subscriptionVersion
    }

    private func recordSubscriptionChange(feedID: Int) {
        appliedSubscriptionVersion = nextSubscriptionVersion()
        subscriptionChangeVersions[feedID] = appliedSubscriptionVersion
    }

    private func confirmSubscription(_ feed: Subscription) -> Subscription {
        recordSubscriptionChange(feedID: feed.id)
        remember(feed)
        return feed
    }

    private func nextDetailRevision() -> Int {
        detailClock += 1
        return detailClock
    }

    private func beginDetailRequest(id: Int) -> Int {
        let request = nextDetailRevision()
        detailRequests[id, default: DetailRequests()].latest = request
        detailRequests[id, default: DetailRequests()].count += 1
        return request
    }

    private func endDetailRequest(id: Int) {
        // A newer response may have been evicted while an older request is still in flight.
        if detailRequests[id]?.count == 1 {
            detailRequests.removeValue(forKey: id)
        } else {
            detailRequests[id]?.count -= 1
        }
    }

    private func applyDetail(_ response: ArticleDetail, request: Int, requestedAt version: Int) -> ArticleDetail {
        var detail = response
        let id = detail.article.id
        let prior = snapshot.details[id]
        detailRequests[id]?.accepted = request
        detail.article = remember(detail.article, requestedAt: version)
        if let prior, detail.contentVersion == prior.contentVersion {
            detail.deviceTranslation = prior.deviceTranslation
        }
        if let prior, detail == prior {
            return prior
        }
        detail.repositoryRevision = nextDetailRevision()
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
        snapshot.unverifiedReadIDs?.remove(value.id)
        if var detail = snapshot.details[value.id],
           detail.article.isRead != value.isRead || detail.article.savedAt != value.savedAt {
            detail.article.isRead = value.isRead
            detail.article.savedAt = value.savedAt
            detail.repositoryRevision = nextDetailRevision()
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
            snapshot.unverifiedReadIDs?.formIntersection(retained)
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
