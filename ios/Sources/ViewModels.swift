import Foundation
import Observation

@MainActor
@Observable
final class SubscriptionsModel {
    private let repository: ReaderRepository
    private(set) var subscriptions: [Subscription] = []
    private(set) var loading = false
    private(set) var error: String?
    private(set) var isUnsubscribing = false
    private(set) var unsubscribeFailure: (feedID: Int, message: String)?

    init(repository: ReaderRepository) {
        self.repository = repository
    }

    func load() async {
        guard !loading && !isUnsubscribing else { return }
        loading = true
        error = nil
        defer { loading = false }
        if subscriptions.isEmpty { subscriptions = await repository.cachedSubscriptions() }
        do {
            subscriptions = try await repository.subscriptions()
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    func add(_ feed: Subscription) {
        subscriptions.removeAll { $0.id == feed.id }
        subscriptions.append(feed)
        subscriptions.sort { $0.title.localizedCompare($1.title) == .orderedAscending }
    }

    func unsubscribe(feedID: Int) async {
        guard !loading && !isUnsubscribing else { return }
        isUnsubscribing = true
        unsubscribeFailure = nil
        defer { isUnsubscribing = false }
        do {
            try await repository.unsubscribe(feedID: feedID)
            subscriptions = await repository.cachedSubscriptions()
        } catch is CancellationError {
        } catch {
            unsubscribeFailure = (feedID, "未能确认取消订阅。\(error.localizedDescription)")
        }
    }
}

@MainActor
@Observable
final class AddSubscriptionModel {
    enum Action: Hashable { case preview, subscribe }

    private let repository: ReaderRepository
    var url = ""
    private(set) var preview: FeedPreview?
    private(set) var error: String?

    init(repository: ReaderRepository) {
        self.repository = repository
    }

    var canPreview: Bool { !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func resetPreview() {
        preview = nil
        error = nil
    }

    func submit(_ action: Action) async -> Subscription? {
        error = nil
        do {
            switch action {
            case .preview:
                preview = try await repository.preview(url: url)
                return nil
            case .subscribe:
                return try await repository.subscribe(url: url)
            }
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
        return nil
    }
}

@MainActor
@Observable
final class ArticleListModel {
    let stream: ArticleStream
    private let repository: ReaderRepository
    private(set) var feed: Subscription?
    private(set) var articles: [Article] = []
    private(set) var error: String?
    private(set) var pagingError: String?
    private(set) var loading = false
    private(set) var loadingMore = false
    private(set) var cursor: String?
    private(set) var isShowingCachedArticles = false

    init(stream: ArticleStream, feed: Subscription?, repository: ReaderRepository) {
        self.stream = stream
        self.feed = feed
        self.repository = repository
    }

    func load(refreshFeed: Bool = false) async {
        guard !loading && !loadingMore else { return }
        loading = true
        isShowingCachedArticles = true
        error = nil
        pagingError = nil
        cursor = nil
        articles.removeAll { !stream.includes($0) }
        defer { loading = false }
        if stream.requiresSubscription || articles.isEmpty {
            articles = await repository.cachedArticles(in: stream)
        }
        do {
            if refreshFeed, case .feed(let id) = stream {
                feed = try await repository.refresh(feedID: id)
            } else if let current = feed {
                feed = await repository.cachedSubscriptions().first { $0.id == current.id } ?? current
            }
            let page = try await repository.articles(in: stream)
            articles = page.items
            cursor = page.nextCursor
            isShowingCachedArticles = false
        } catch is CancellationError {
        } catch {
            if stream.requiresSubscription {
                articles = await repository.cachedArticles(in: stream)
            }
            self.error = error.localizedDescription
        }
    }

    func loadMore() async {
        guard let cursor, !loading, !loadingMore else { return }
        loadingMore = true
        pagingError = nil
        defer { loadingMore = false }
        do {
            let page = try await repository.articles(in: stream, cursor: cursor)
            let known = Set(articles.map(\.id))
            articles.append(contentsOf: page.items.filter { !known.contains($0.id) })
            self.cursor = page.nextCursor
        } catch is CancellationError {
        } catch {
            pagingError = error.localizedDescription
        }
    }

    func apply(_ article: Article) {
        guard let index = articles.firstIndex(where: { $0.id == article.id }) else { return }
        articles[index] = article
    }
}

@MainActor
@Observable
final class ArticleReaderModel {
    private let repository: ReaderRepository
    let initial: Article
    private(set) var detail: ArticleDetail?
    private(set) var loading = false
    private(set) var error: String?
    private(set) var actionError: String?
    private(set) var translating = false
    private(set) var translationError: String?
    private(set) var showingTranslation = false

    init(article: Article, repository: ReaderRepository) {
        initial = article
        self.repository = repository
    }

    var article: Article { detail?.article ?? initial }
    var canEdit: Bool { !loading && error == nil && detail != nil }

    func load() async {
        guard !loading else { return }
        loading = true
        error = nil
        actionError = nil
        defer { loading = false }
        if detail == nil, let cached = await repository.cachedDetail(id: initial.id) {
            display(cached)
        }
        do {
            display(try await repository.detail(id: initial.id))
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    func update(_ change: ArticleChange) async -> Article? {
        actionError = nil
        do {
            display(try await repository.update(id: initial.id, change: change))
            return article
        } catch is CancellationError {
        } catch {
            actionError = error.localizedDescription
        }
        return nil
    }

    func translate() async {
        guard !translating, detail?.translation == nil else { return }
        translating = true
        translationError = nil
        defer { translating = false }
        do {
            let translation = try await repository.translate(id: initial.id)
            detail?.translation = translation
            showingTranslation = true
        } catch is CancellationError {
        } catch {
            translationError = error.localizedDescription
        }
    }

    func toggleTranslation() {
        guard detail?.translation != nil else { return }
        showingTranslation.toggle()
    }

    private func display(_ articleDetail: ArticleDetail) {
        let hadTranslation = detail?.translation != nil
        detail = articleDetail
        if articleDetail.translation == nil {
            showingTranslation = false
        } else if !hadTranslation {
            showingTranslation = true
        }
    }
}
