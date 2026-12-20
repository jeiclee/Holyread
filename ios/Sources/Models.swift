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

struct CatalogFeed: Identifiable, Sendable {
    let id: Int
    let name: String
    let description: String
    let category: String?
    let keywords: [String]
    let country: String?
    let language: String?
    let iconURL: URL?
    let feedURL: URL
    var isSubscribed: Bool
}

struct Article: Codable, Hashable, Identifiable, Sendable {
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

struct ArticleDetail: Codable, Equatable, Sendable {
    struct ContentVersion: Equatable, Sendable {
        let title: String
        let body: String
        let isSummary: Bool
    }

    var article: Article
    let body: String
    let bodyIsSummary: Bool
    let images: [ArticleImageSource]
    var translation: ArticleTranslation?
    var deviceTranslation: DeviceArticleTranslation?
    var repositoryRevision = 0

    var hasReadableBody: Bool { body.contains { !$0.isWhitespace } }
    var preferredTranslation: ArticleTranslation? { deviceTranslation?.translation ?? translation }
    var contentVersion: ContentVersion {
        ContentVersion(title: article.title, body: body, isSummary: bodyIsSummary)
    }

    private enum CodingKeys: String, CodingKey {
        case article, body, bodyIsSummary, translation, deviceTranslation
        case images = "imageURLs"
    }

    init(article: Article, body: String, bodyIsSummary: Bool, images: [ArticleImageSource] = [],
         translation: ArticleTranslation?) {
        self.article = article
        self.body = body
        self.bodyIsSummary = bodyIsSummary
        self.images = images
        self.translation = translation
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        article = try fields.decode(Article.self, forKey: .article)
        body = try fields.decode(String.self, forKey: .body)
        bodyIsSummary = try fields.decode(Bool.self, forKey: .bodyIsSummary)
        images = try fields.decodeIfPresent(ArticleImageLinks.self, forKey: .images)?.images ?? []
        translation = try fields.decodeIfPresent(ArticleTranslation.self, forKey: .translation)
        deviceTranslation = try fields.decodeIfPresent(DeviceArticleTranslation.self, forKey: .deviceTranslation)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.article == rhs.article && lhs.body == rhs.body && lhs.bodyIsSummary == rhs.bodyIsSummary
            && lhs.images == rhs.images && lhs.translation == rhs.translation
            && lhs.deviceTranslation == rhs.deviceTranslation
    }
}

struct DeviceArticleTranslation: Codable, Equatable, Sendable {
    let profileIdentifier: Data
    let model: String
    let translation: ArticleTranslation
}

struct ArticleImageSource: Encodable, Hashable, Sendable {
    let rawValue: String
    let url: URL

    init?(_ value: String) {
        guard let url = ArticleImageAddress.url(from: value) else { return nil }
        rawValue = value
        self.url = url
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(rawValue)
    }
}

struct ArticleImageLinks: Decodable, Sendable {
    let images: [ArticleImageSource]

    init(from decoder: Decoder) throws {
        var images: [ArticleImageSource] = []
        if var items = try? decoder.unkeyedContainer() {
            while !items.isAtEnd {
                let item = try items.superDecoder()
                if let value = try? item.singleValueContainer().decode(String.self),
                   let image = ArticleImageSource(value) {
                    images.append(image)
                }
            }
        }
        self.images = images
    }
}

struct ArticleTranslation: Codable, Equatable, Sendable {
    let content: String
    let translatedAt: Date
}

struct ArticlePage: Sendable {
    let items: [Article]
    let nextCursor: String?
}

struct SubscriptionRefreshBatch: Decodable, Sendable {
    enum Status: String, Decodable, Sendable {
        case queued, running, completed, failed

        var isFinished: Bool { self == .completed || self == .failed }
    }

    struct Source: Decodable, Identifiable, Sendable {
        enum Status: String, Decodable, Sendable {
            case queued, running, updated, failed, skipped
            case noNewArticles = "no_new_articles"
            case notModified = "not_modified"
        }

        let feedId: Int
        let title: String
        let status: Status
        let newArticles: Int
        let message: String?
        var id: Int { feedId }
    }

    let id: UUID
    let status: Status
    let totalSources: Int
    let completedSources: Int
    let newArticles: Int
    let successfulSources: Int
    let sources: [Source]
}

struct MarkAllReadReceipt: Decodable, Sendable {
    let operationId: UUID
    let updatedCount: Int
}

struct FullTextProgress: Decodable, Sendable {
    enum Status: String, Decodable, Sendable {
        case queued, running, retrying, completed, failed

        var isWorking: Bool { self == .queued || self == .running }
    }

    let articleId: Int
    let status: Status
    let message: String?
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
