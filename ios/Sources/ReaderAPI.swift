import Foundation
import OSLog

enum ReaderError: LocalizedError {
    case service(String)
    case offline
    case requestTimedOut
    case resourceMissing(String)
    case malformedResponse
    case articleUpdated

    var errorDescription: String? {
        switch self {
        case .service(let message): message
        case .offline: "无法连接到阅读服务，请确认本地后端已启动。"
        case .requestTimedOut: "请求超时，请联网后查询操作结果。"
        case .resourceMissing(let message): message
        case .malformedResponse: "阅读服务返回了无法识别的数据，请重试。"
        case .articleUpdated: "正文已更新，可以为当前内容重新翻译。"
        }
    }
}

struct FeedResponse: Decodable, Sendable {
    let id: Int
    let url: URL
    let title: String
    let description: String
    let fetchedAt: Date

    var subscription: Subscription {
        Subscription(id: id, url: url, title: title, description: description, fetchedAt: fetchedAt)
    }
}

struct PreviewResponse: Decodable, Sendable {
    struct Headline: Decodable, Sendable {
        let title: String
    }

    let title: String
    let description: String
    let articles: [Headline]

    var preview: FeedPreview {
        FeedPreview(title: title, description: description, articleTitles: articles.map(\.title))
    }
}

struct CatalogFeedResponse: Decodable, Sendable {
    let feedId: Int
    let name: String
    let description: String
    let category: String?
    let keywords: [String]
    let country: String?
    let language: String?
    let iconUrl: URL?
    let feedUrl: URL
    let isSubscribed: Bool

    var feed: CatalogFeed {
        CatalogFeed(id: feedId, name: name, description: description, category: category,
                    keywords: keywords, country: country, language: language, iconURL: iconUrl,
                    feedURL: feedUrl, isSubscribed: isSubscribed)
    }
}

struct ArticleResponse: Decodable, Sendable {
    let id: Int
    let feedId: Int
    let feedTitle: String
    let title: String
    let author: String?
    let url: URL?
    let summary: String
    let publishedAt: Date?
    let sortAt: Date
    let isRead: Bool
    let savedAt: Date?
    let body: String?
    let bodyIsSummary: Bool?
    let imageUrls: ArticleImageLinks?
    let translation: TranslationResponse?

    var article: Article {
        Article(id: id, feedID: feedId, feedTitle: feedTitle, title: title, author: author,
                url: url, summary: summary, publishedAt: publishedAt, sortAt: sortAt,
                isRead: isRead, savedAt: savedAt)
    }

    func detail() throws -> ArticleDetail {
        guard let body, let bodyIsSummary else { throw ReaderError.malformedResponse }
        return ArticleDetail(article: article, body: body, bodyIsSummary: bodyIsSummary,
                             images: imageUrls?.images ?? [], translation: translation?.model)
    }
}

struct TranslationResponse: Decodable, Sendable {
    let translatedContent: String
    let translatedAt: Date

    var model: ArticleTranslation {
        ArticleTranslation(content: translatedContent, translatedAt: translatedAt)
    }
}

struct PageResponse: Decodable, Sendable {
    let items: [ArticleResponse]
    let nextCursor: String?
}

struct ReaderAPI: Sendable {
    private struct Failure: Decodable {
        let message: String
    }

    let baseURL: URL
    private let session: URLSession
    private let logger = Logger(subsystem: "com.holyread.reader", category: "API")

    static var defaultBaseURL: URL {
        #if DEBUG
        if let value = ProcessInfo.processInfo.environment["HOLYREAD_API_BASE_URL"],
           let url = URL(string: value), url.host != nil {
            return url
        }
        #endif
        #if targetEnvironment(simulator)
        let allowLoopbackHTTP = true
        #else
        let allowLoopbackHTTP = false
        #endif
        let configured = Bundle.main.object(forInfoDictionaryKey: "HolyreadAPIBaseURL") as? String
        if let url = deploymentURL(configured, allowLoopbackHTTP: allowLoopbackHTTP) {
            return url
        }
        return URL(string: "http://localhost:8000")!
    }

    static func deploymentURL(_ value: String?, allowLoopbackHTTP: Bool = false) -> URL? {
        guard let value, let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        let isLoopback = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
        guard scheme == "https" || (allowLoopbackHTTP && scheme == "http" && isLoopback) else { return nil }
        return components.url
    }

    init(baseURL: URL, session: URLSession? = nil) {
        self.baseURL = baseURL
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 25
        self.session = session ?? URLSession(configuration: configuration)
    }

    func get<Response: Decodable & Sendable>(
        _ path: String, query: [URLQueryItem] = []
    ) async throws -> Response {
        try await request(path, method: "GET", query: query)
    }

    func catalogFeeds(
        query: String?, category: String?, limit: Int, offset: Int
    ) async throws -> [CatalogFeedResponse] {
        var items = [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset))
        ]
        if let query = query?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
            items.append(URLQueryItem(name: "q", value: query))
        }
        if let category = category?.trimmingCharacters(in: .whitespacesAndNewlines), !category.isEmpty {
            items.append(URLQueryItem(name: "category", value: category))
        }
        return try await get("catalog/feeds", query: items)
    }

    func write<Response: Decodable & Sendable>(
        _ path: String, method: String = "POST", body: [String: any Sendable] = [:]
    ) async throws -> Response {
        let encoded = try JSONSerialization.data(withJSONObject: body)
        return try await request(path, method: method, body: encoded)
    }

    func delete(_ path: String) async throws {
        _ = try await responseData(path, method: "DELETE")
    }

    private func request<Response: Decodable & Sendable>(
        _ path: String, method: String, query: [URLQueryItem] = [], body: Data? = nil
    ) async throws -> Response {
        let data = try await responseData(path, method: method, query: query, body: body)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(Response.self, from: data)
        } catch {
            logger.error("Could not decode API response.")
            throw ReaderError.malformedResponse
        }
    }

    private func responseData(
        _ path: String, method: String, query: [URLQueryItem] = [], body: Data? = nil
    ) async throws -> Data {
        let endpoint = baseURL.appending(path: "api/v1").appending(path: path)
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw ReaderError.malformedResponse
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw ReaderError.malformedResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            logger.warning("Request failed (\(method, privacy: .public)): \(error.errorCode)")
            if error.code == .timedOut { throw ReaderError.requestTimedOut }
            throw ReaderError.offline
        }
        guard let response = response as? HTTPURLResponse else {
            throw ReaderError.malformedResponse
        }
        guard (200..<300).contains(response.statusCode) else {
            logger.warning("API returned HTTP \(response.statusCode)")
            let payload = try? JSONDecoder().decode(Failure.self, from: data)
            if response.statusCode == 404 {
                throw ReaderError.resourceMissing(payload?.message ?? "暂时找不到这项操作或内容。")
            }
            throw ReaderError.service(payload?.message ?? "阅读服务暂时不可用，请稍后重试。")
        }
        return data
    }
}
