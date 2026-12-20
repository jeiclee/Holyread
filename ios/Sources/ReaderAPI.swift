import Foundation
import OSLog

enum ReaderError: LocalizedError {
    case service(String)
    case offline
    case malformedResponse

    var errorDescription: String? {
        switch self {
        case .service(let message): message
        case .offline: "无法连接到阅读服务，请确认本地后端已启动。"
        case .malformedResponse: "阅读服务返回了无法识别的数据，请重试。"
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
    let translation: TranslationResponse?

    var article: Article {
        Article(id: id, feedID: feedId, feedTitle: feedTitle, title: title, author: author,
                url: url, summary: summary, publishedAt: publishedAt, sortAt: sortAt,
                isRead: isRead, savedAt: savedAt)
    }

    func detail() throws -> ArticleDetail {
        guard let body, let bodyIsSummary else { throw ReaderError.malformedResponse }
        return ArticleDetail(article: article, body: body, bodyIsSummary: bodyIsSummary,
                             translation: translation?.model)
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
    private struct Failure: Decodable { let message: String }

    let baseURL: URL
    private let session: URLSession
    private let translationSession: URLSession
    private let logger = Logger(subsystem: "com.holyread.reader", category: "API")

    static var developmentURL: URL {
        #if DEBUG
        if let value = ProcessInfo.processInfo.environment["HOLYREAD_API_BASE_URL"],
           let url = URL(string: value), url.host != nil {
            return url
        }
        #endif
        return URL(string: "http://localhost:8000")!
    }

    init(baseURL: URL, session: URLSession? = nil) {
        self.baseURL = baseURL
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 25
        self.session = session ?? URLSession(configuration: configuration)
        configuration.timeoutIntervalForRequest = 135
        configuration.timeoutIntervalForResource = 140
        translationSession = URLSession(configuration: configuration)
    }

    func get<Response: Decodable & Sendable>(
        _ path: String, query: [URLQueryItem] = []
    ) async throws -> Response {
        try await request(path, method: "GET", query: query)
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

    func translate(id: Int) async throws -> ArticleTranslation {
        let response: TranslationResponse = try await request(
            "articles/\(id)/translate", method: "POST", requestSession: translationSession
        )
        return response.model
    }

    private func request<Response: Decodable & Sendable>(
        _ path: String, method: String, query: [URLQueryItem] = [], body: Data? = nil,
        requestSession: URLSession? = nil
    ) async throws -> Response {
        let data = try await responseData(path, method: method, query: query, body: body,
                                          requestSession: requestSession)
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
        _ path: String, method: String, query: [URLQueryItem] = [], body: Data? = nil,
        requestSession: URLSession? = nil
    ) async throws -> Data {
        let endpoint = baseURL.appending(path: "api/v1").appending(path: path)
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw ReaderError.malformedResponse
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw ReaderError.malformedResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: requestSession == nil ? 20 : 135)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await (requestSession ?? session).data(for: request)
            try Task.checkCancellation()
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            logger.warning("Request failed (\(method, privacy: .public)): \(error.errorCode)")
            if error.code == .timedOut && requestSession != nil {
                throw ReaderError.service("等待译文超时，请稍后重试。")
            }
            throw ReaderError.offline
        }
        guard let response = response as? HTTPURLResponse else {
            throw ReaderError.malformedResponse
        }
        guard (200..<300).contains(response.statusCode) else {
            logger.warning("API returned HTTP \(response.statusCode)")
            let payload = try? JSONDecoder().decode(Failure.self, from: data)
            throw ReaderError.service(payload?.message ?? "阅读服务暂时不可用，请稍后重试。")
        }
        return data
    }
}
