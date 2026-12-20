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
        subscriptions = await repository.cachedSubscriptions()
        do {
            subscriptions = try await repository.subscriptions()
        } catch is CancellationError {
        } catch {
            subscriptions = await repository.cachedSubscriptions()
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
    private var listVersion = 0
    private(set) var feed: Subscription?
    private(set) var articles: [Article] = []
    private(set) var error: String?
    private(set) var feedRefreshError: String?
    private(set) var pagingError: String?
    private(set) var loading = false
    private(set) var loadingMore = false
    private(set) var refreshingFeed = false
    private(set) var cursor: String?
    private(set) var isShowingCachedArticles = false
    private(set) var updatingFavoriteIDs: Set<Int> = []
    private(set) var updatingReadIDs: Set<Int> = []

    init(stream: ArticleStream, feed: Subscription?, repository: ReaderRepository) {
        self.stream = stream
        self.feed = feed
        self.repository = repository
    }

    func load() async {
        guard !Task.isCancelled else { return }
        // A reload replaces the old page sequence, including requests still in flight.
        listVersion += 1
        let version = listVersion
        loading = true
        loadingMore = false
        isShowingCachedArticles = true
        error = nil
        pagingError = nil
        cursor = nil
        articles.removeAll { !stream.includes($0) }
        defer { if listVersion == version { loading = false } }
        if stream.requiresSubscription || stream == .saved || articles.isEmpty {
            let cached = await repository.cachedArticles(in: stream)
            guard isCurrent(version) else { return }
            articles = cached
        }
        do {
            if let current = feed {
                let cached = await repository.cachedSubscriptions().first { $0.id == current.id }
                guard isCurrent(version) else { return }
                feed = cached ?? current
            }
            let page = try await repository.articles(in: stream)
            guard isCurrent(version) else { return }
            articles = page.items
            cursor = page.nextCursor
            isShowingCachedArticles = false
        } catch is CancellationError {
        } catch {
            guard isCurrent(version) else { return }
            if stream.requiresSubscription || stream == .saved {
                let cached = await repository.cachedArticles(in: stream)
                guard isCurrent(version) else { return }
                articles = cached
            }
            self.error = error.localizedDescription
        }
    }

    func refreshFeed() async {
        guard case .feed(let id) = stream, !loading, !refreshingFeed, !Task.isCancelled else { return }
        refreshingFeed = true
        feedRefreshError = nil
        defer { refreshingFeed = false }
        do {
            feed = try await repository.refresh(feedID: id)
            await load()
        } catch is CancellationError {
        } catch {
            feedRefreshError = "未能刷新订阅源。\(error.localizedDescription)"
        }
    }

    func loadMore() async {
        guard let cursor, !loading, !loadingMore else { return }
        let version = listVersion
        loadingMore = true
        pagingError = nil
        defer { if listVersion == version { loadingMore = false } }
        do {
            let page = try await repository.articles(in: stream, cursor: cursor)
            guard isCurrent(version) else { return }
            let known = Set(articles.map(\.id))
            articles.append(contentsOf: page.items.filter { !known.contains($0.id) })
            self.cursor = page.nextCursor
        } catch is CancellationError {
        } catch {
            guard isCurrent(version) else { return }
            pagingError = error.localizedDescription
        }
    }

    private func isCurrent(_ version: Int) -> Bool {
        listVersion == version && !Task.isCancelled
    }

    func toggleFavorite(for article: Article) async throws {
        guard !updatingReadIDs.contains(article.id),
              updatingFavoriteIDs.insert(article.id).inserted else { return }
        defer { updatingFavoriteIDs.remove(article.id) }
        let update = try await repository.update(id: article.id, change: .saved(!article.isSaved))
        apply(update.article)
    }

    func toggleRead(for article: Article) async throws {
        guard !updatingFavoriteIDs.contains(article.id),
              updatingReadIDs.insert(article.id).inserted else { return }
        defer { updatingReadIDs.remove(article.id) }
        let update = try await repository.update(id: article.id, change: .read(!article.isRead))
        apply(update.article)
    }

    func apply(_ article: Article) {
        articles.removeAll { $0.id == article.id }
        guard stream.includes(article) else { return }
        let index = articles.firstIndex { stream.isOrderedBefore(article, $0) } ?? articles.endIndex
        articles.insert(article, at: index)
    }
}

@MainActor
@Observable
final class HomeReadingModel {
    enum Action { case refresh, markRead, check }

    private let repository: ReaderRepository
    private let pollDelay: Duration
    private(set) var action: Action?
    private(set) var refreshBatch: SubscriptionRefreshBatch?
    private(set) var markedCount: Int?
    private(set) var error: String?
    private(set) var hasPendingResult = false
    private(set) var reloadRevision = 0
    private(set) var readRevision = 0

    init(repository: ReaderRepository, pollDelay: Duration = .seconds(1)) {
        self.repository = repository
        self.pollDelay = pollDelay
    }

    func refresh() async {
        await perform(.refresh) {
            refreshBatch = nil
            markedCount = nil
            try await waitForRefresh(repository.startSubscriptionRefresh())
        }
    }

    func markAllRead() async {
        await perform(.markRead) {
            markedCount = nil
            accept(try await repository.markAllRead())
        }
    }

    func checkPendingResults() async {
        let pending = await repository.pendingHomeActions()
        guard pending.refresh || pending.markRead else { return }
        await perform(.check) {
            var readError: Error?
            if pending.markRead {
                do {
                    if let receipt = try await repository.markAllReadReceipt() { accept(receipt) }
                } catch {
                    readError = error
                }
            }
            if pending.refresh {
                try await waitForRefresh(repository.subscriptionRefreshProgress())
            }
            if let readError { throw readError }
        }
    }

    private func perform(_ action: Action, work: () async throws -> Void) async {
        guard self.action == nil, !Task.isCancelled else { return }
        self.action = action
        error = nil
        defer { self.action = nil }
        do {
            try await work()
        } catch is CancellationError {
        } catch ReaderError.resourceMissing {
            error = "暂未找到这次操作的回执。可再次查询，或明确确认后重试。"
        } catch {
            self.error = error.localizedDescription
        }
        let pending = await repository.pendingHomeActions()
        hasPendingResult = pending.refresh || pending.markRead
    }

    private func waitForRefresh(_ initial: SubscriptionRefreshBatch?) async throws {
        var batch = initial
        for _ in 0..<120 {
            guard let current = batch else { return }
            refreshBatch = current
            if current.status.isFinished {
                reloadRevision += 1
                return
            }
            try await Task.sleep(for: pollDelay)
            batch = try await repository.subscriptionRefreshProgress()
        }
        refreshBatch = batch
        if batch?.status.isFinished == true { reloadRevision += 1 }
    }

    private func accept(_ receipt: MarkAllReadReceipt) {
        markedCount = receipt.updatedCount
        readRevision += 1
        reloadRevision += 1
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
    private(set) var translationProfile: TranslationProfile?
    private(set) var showingTranslation = false
    private(set) var checkingFullTextStatus = false
    private(set) var fetchingFullText = false
    private(set) var fullTextProgress: FullTextProgress?
    private(set) var fullTextError: String?
    private var displayedRevision = 0

    init(article: Article, repository: ReaderRepository) {
        initial = article
        self.repository = repository
    }

    var article: Article { detail?.article ?? initial }
    var canEdit: Bool { !loading && error == nil && detail != nil }
    var hasCurrentTranslation: Bool {
        guard let translationProfile else { return false }
        return detail?.deviceTranslation?.profileIdentifier == translationProfile.cacheIdentifier
    }
    var canFetchFullText: Bool {
        guard let detail, detail.bodyIsSummary || !detail.hasReadableBody,
              let scheme = article.url?.scheme?.lowercased() else { return false }
        return scheme == "https" || scheme == "http"
    }

    var hasFullTextToCheck: Bool {
        guard let status = fullTextProgress?.status else { return false }
        return status != .failed
    }

    func load() async {
        guard !loading else { return }
        loading = true
        error = nil
        actionError = nil
        defer { loading = false }
        await reloadTranslationProfile()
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

    func reloadTranslationProfile() async {
        do {
            let selected = try await repository.translationProfile()
            if translationProfile != selected { translationError = nil }
            translationProfile = selected
        } catch {
            translationProfile = nil
            translationError = error.localizedDescription
        }
    }

    func update(_ change: ArticleChange) async -> Article? {
        actionError = nil
        do {
            let updated = try await repository.update(id: initial.id, change: change)
            if let fresh = updated.detail {
                display(fresh)
            } else if var visible = detail {
                switch change {
                case .read: visible.article.isRead = updated.article.isRead
                case .saved: visible.article.savedAt = updated.article.savedAt
                }
                detail = visible
            }
            return updated.article
        } catch is CancellationError {
        } catch {
            actionError = error.localizedDescription
        }
        return nil
    }

    func checkFullTextStatus() async {
        guard canFetchFullText, error == nil, !loading, !fetchingFullText, !checkingFullTextStatus,
              !Task.isCancelled else { return }
        checkingFullTextStatus = true
        defer { checkingFullTextStatus = false }
        do {
            let progress = try await repository.fullTextProgress(id: initial.id)
            try Task.checkCancellation()
            fullTextProgress = progress
            fullTextError = nil
            if progress?.status == .completed { await load() }
        } catch {
            // The summary remains readable even if the optional status request fails.
        }
    }

    func fetchFullText() async {
        guard canFetchFullText, !loading, !fetchingFullText, !checkingFullTextStatus else { return }
        fetchingFullText = true
        fullTextError = nil
        defer { fetchingFullText = false }
        do {
            if hasFullTextToCheck {
                fullTextProgress = try await repository.fullTextProgress(id: initial.id)
            } else {
                fullTextProgress = try await repository.requestFullText(id: initial.id)
            }
            for _ in 0..<20 {
                guard fullTextProgress?.status.isWorking == true else { break }
                try await Task.sleep(for: .seconds(1))
                fullTextProgress = try await repository.fullTextProgress(id: initial.id)
            }
            if fullTextProgress?.status == .completed { await load() }
        } catch is CancellationError {
        } catch {
            fullTextError = error.localizedDescription
        }
    }

    func translate() async {
        guard !translating, !loading, let source = detail, source.hasReadableBody,
              !hasCurrentTranslation else { return }
        translating = true
        translationError = nil
        defer { translating = false }
        do {
            let outcome = try await repository.translate(id: initial.id, source: source.contentVersion)
            display(outcome.detail)
            if outcome.sourceChanged || detail?.contentVersion != source.contentVersion {
                translationError = ReaderError.articleUpdated.localizedDescription
            } else {
                showingTranslation = true
            }
        } catch is CancellationError {
        } catch {
            if detail?.contentVersion == source.contentVersion {
                translationError = error.localizedDescription
            }
        }
    }

    func toggleTranslation() {
        guard detail?.preferredTranslation != nil else { return }
        showingTranslation.toggle()
    }

    private func display(_ articleDetail: ArticleDetail) {
        guard articleDetail.repositoryRevision >= displayedRevision else { return }
        displayedRevision = articleDetail.repositoryRevision
        guard detail != articleDetail else { return }
        if detail?.contentVersion != articleDetail.contentVersion { translationError = nil }
        let hadTranslation = detail?.preferredTranslation != nil
        detail = articleDetail
        if articleDetail.preferredTranslation == nil {
            showingTranslation = false
        } else if !hadTranslation {
            showingTranslation = true
        }
    }
}
