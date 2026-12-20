import Foundation
import Observation

@MainActor
@Observable
final class DiscoverModel {
    enum Category: String, CaseIterable, Hashable {
        case all = "全部"
        case world = "World"
        case technology = "Technology"
        case science = "Science"

        var filter: String? { self == .all ? nil : rawValue }
    }

    struct Filters: Equatable {
        let query: String
        let category: Category
    }

    private struct SubscriptionFailure {
        let target: Bool
        let message: String
    }

    private let repository: ReaderRepository
    private let pageSize: Int
    private var activeFilters: Filters?
    private var requestVersion = 0
    private var confirmedSubscriptionVersion = 0
    private var nextOffset: Int?
    private var subscriptionFailures: [Int: SubscriptionFailure] = [:]

    var query = ""
    var category: Category = .all
    private(set) var feeds: [CatalogFeed] = []
    private(set) var isLoading = true
    private(set) var isLoadingMore = false
    private(set) var error: String?
    private(set) var pagingError: String?
    private(set) var updatingSubscriptionIDs: Set<Int> = []

    var filters: Filters {
        Filters(query: query.trimmingCharacters(in: .whitespacesAndNewlines), category: category)
    }

    var hasMore: Bool { nextOffset != nil }

    init(repository: ReaderRepository, pageSize: Int = 20) {
        self.repository = repository
        self.pageSize = pageSize
    }

    func setSubscribed(_ target: Bool, feedID: Int) async {
        guard let feed = feeds.first(where: { $0.id == feedID }),
              feed.isSubscribed != target, updatingSubscriptionIDs.insert(feedID).inserted else { return }
        subscriptionFailures[feedID] = nil
        defer { updatingSubscriptionIDs.remove(feedID) }

        do {
            if target {
                _ = try await repository.subscribe(feedID: feedID)
            } else {
                try await repository.unsubscribe(feedID: feedID)
            }
            confirmedSubscriptionVersion += 1
            if let index = feeds.firstIndex(where: { $0.id == feedID }) {
                feeds[index].isSubscribed = target
            }
        } catch is CancellationError {
        } catch {
            let action = target ? "添加订阅" : "取消订阅"
            subscriptionFailures[feedID] = SubscriptionFailure(
                target: target, message: "未能确认\(action)。\(error.localizedDescription)"
            )
        }
    }

    func subscriptionError(for feed: CatalogFeed) -> String? {
        guard let failure = subscriptionFailures[feed.id], failure.target != feed.isSubscribed else { return nil }
        return failure.message
    }

    func load(debounceSearch: Bool = false) async {
        guard !Task.isCancelled else { return }
        let filters = self.filters
        let previous = activeFilters
        let waitForTyping = debounceSearch && previous?.category == filters.category
            && previous?.query != filters.query
        if previous != filters {
            feeds = []
            nextOffset = nil
        }
        activeFilters = filters
        requestVersion += 1
        let version = requestVersion
        isLoading = true
        isLoadingMore = false
        error = nil
        pagingError = nil
        defer { if requestVersion == version { isLoading = false } }

        do {
            if !feeds.isEmpty {
                let confirmedAt = confirmedSubscriptionVersion
                let updated = await repository.applyingConfirmedSubscriptionChanges(to: feeds)
                guard isCurrent(filters, version: version) else { return }
                if confirmedAt == confirmedSubscriptionVersion { feeds = updated }
            }
            if waitForTyping { try await Task.sleep(for: .milliseconds(300)) }
            let page = try await fetch(filters, offset: 0, version: version)
            guard isCurrent(filters, version: version) else { return }
            feeds = page
            nextOffset = page.count == pageSize ? page.count : nil
        } catch is CancellationError {
        } catch {
            guard isCurrent(filters, version: version) else { return }
            self.error = error.localizedDescription
        }
    }

    func loadMore() async {
        let filters = self.filters
        guard !isLoading, !isLoadingMore, activeFilters == filters, let offset = nextOffset else { return }
        let version = requestVersion
        isLoadingMore = true
        pagingError = nil
        defer { if requestVersion == version { isLoadingMore = false } }

        do {
            let page = try await fetch(filters, offset: offset, version: version)
            guard isCurrent(filters, version: version) else { return }
            let existing = Set(feeds.map(\.id))
            feeds.append(contentsOf: page.filter { !existing.contains($0.id) })
            nextOffset = page.count == pageSize ? offset + page.count : nil
        } catch is CancellationError {
        } catch {
            guard isCurrent(filters, version: version) else { return }
            pagingError = error.localizedDescription
        }
    }

    private func fetch(_ filters: Filters, offset: Int, version: Int) async throws -> [CatalogFeed] {
        while isCurrent(filters, version: version) {
            let confirmedAt = confirmedSubscriptionVersion
            let page = try await repository.catalogFeeds(query: filters.query, category: filters.category.filter,
                                                         limit: pageSize, offset: offset)
            // A write can be confirmed on the main actor before this page is applied.
            if confirmedAt == confirmedSubscriptionVersion { return page }
        }
        throw CancellationError()
    }

    private func isCurrent(_ filters: Filters, version: Int) -> Bool {
        !Task.isCancelled && requestVersion == version && self.filters == filters
    }
}
