import Foundation

struct Subscription: Codable, Hashable, Identifiable, Sendable {
    let id: Int
    let url: URL
    let title: String
    let description: String
    let fetchedAt: Date
}

struct FeedPreview: Sendable {
    let title: String
    let description: String
    let articleTitles: [String]
}

struct Article: Codable, Identifiable, Sendable {
    let id: Int
    let feedID: Int
    let feedTitle: String
    let title: String
    let author: String?
    let url: URL?
    let summary: String
    let publishedAt: Date?
    let sortAt: Date
    var isRead: Bool
    var savedAt: Date?

    var isSaved: Bool { savedAt != nil }
}

struct ArticleDetail: Codable, Sendable {
    var article: Article
    let body: String
    let bodyIsSummary: Bool
    var translation: ArticleTranslation?
}

struct ArticleTranslation: Codable, Sendable {
    let content: String
    let translatedAt: Date
}

struct ArticlePage: Sendable {
    let items: [Article]
    let nextCursor: String?
}

enum ArticleStream: Hashable, Sendable {
    case all
    case unread
    case saved
    case feed(Int)

    var requiresSubscription: Bool { self == .all || self == .unread }

    var key: String {
        switch self {
        case .all: "all"
        case .unread: "unread"
        case .saved: "saved"
        case .feed: "feed"
        }
    }

    var title: String {
        switch self {
        case .all: "全部文章"
        case .unread: "未读文章"
        case .saved: "收藏"
        case .feed: "订阅文章"
        }
    }

    func includes(_ article: Article) -> Bool {
        switch self {
        case .all: true
        case .unread: !article.isRead
        case .saved: article.isSaved
        case .feed(let id): article.feedID == id
        }
    }

    func isOrderedBefore(_ lhs: Article, _ rhs: Article) -> Bool {
        let lhsDate = self == .saved ? lhs.savedAt ?? lhs.sortAt : lhs.sortAt
        let rhsDate = self == .saved ? rhs.savedAt ?? rhs.sortAt : rhs.sortAt
        if lhsDate == rhsDate { return lhs.id > rhs.id }
        return lhsDate > rhsDate
    }
}

enum ArticleChange: Equatable, Sendable {
    case saved(Bool)
    case read(Bool)
}
