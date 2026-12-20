import CryptoKit
import Darwin
import Foundation
import ImageIO

enum ArticleImageAddress {
    static func url(from value: String) -> URL? {
        guard let components = URLComponents(string: value),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              let url = components.url, let host = url.host, allows(host) else { return nil }
        if let port = components.port, !(1...65535).contains(port) { return nil }
        return url
    }

    static func allows(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if let publicIP = isPublicIP(host) { return publicIP }
        let localNames = [".localhost", ".local", ".localdomain", ".lan", ".internal", ".home.arpa"]
        return host.contains(".") && !host.contains(":") && !host.contains("%")
            && !localNames.contains(where: { host.hasSuffix($0) })
    }

    private static func isPublicIP(_ host: String) -> Bool? {
        var ipv4 = in_addr()
        if inet_aton(host, &ipv4) != 0 {
            return isPublicIPv4(UInt32(bigEndian: ipv4.s_addr))
        }
        var ipv6 = in6_addr()
        guard inet_pton(AF_INET6, host, &ipv6) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
        if bytes.prefix(10).allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
            let address = bytes.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            return isPublicIPv4(address)
        }
        return (0x20...0x3f).contains(bytes[0])
            && !(bytes[0] == 0x20 && bytes[1] == 0x02)
            && !bytes.starts(with: [0x20, 0x01, 0x00, 0x00])
            && !bytes.starts(with: [0x20, 0x01, 0x0d, 0xb8])
    }

    private static func isPublicIPv4(_ address: UInt32) -> Bool {
        switch (address >> 24, (address >> 16) & 0xff, (address >> 8) & 0xff) {
        case (0, _, _), (10, _, _), (127, _, _), (169, 254, _), (172, 16...31, _),
             (192, 168, _), (100, 64...127, _), (198, 18...19, _), (224...255, _, _),
             (192, 0, 0), (192, 0, 2), (198, 51, 100), (203, 0, 113):
            return false
        default:
            return true
        }
    }

}

actor ArticleImageLoader {
    enum LoadError: Error, Equatable {
        case unsafeAddress
        case unavailable
        case unsupportedFormat
        case tooLarge
    }

    static let shared = ArticleImageLoader()

    private let session: URLSession
    private let maximumBytes: Int
    private let maximumConcurrent: Int
    private let cache = NSCache<NSURL, CGImage>()
    private var active = 0
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(configuration: URLSessionConfiguration = .ephemeral,
         maximumBytes: Int = 8 * 1024 * 1024, maximumConcurrent: Int = 3) {
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.httpAdditionalHeaders = nil
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 20
        session = URLSession(configuration: configuration, delegate: RejectImageRedirects(),
                             delegateQueue: nil)
        self.maximumBytes = maximumBytes
        self.maximumConcurrent = maximumConcurrent
        cache.countLimit = 12
        cache.totalCostLimit = 32 * 1024 * 1024
    }

    func load(articleID: Int, source: ArticleImageSource, baseURL: URL) async throws -> CGImage {
        guard articleID > 0,
              let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.scheme?.lowercased() == "https"
                || (components.scheme?.lowercased() == "http"
                    && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)) else {
            throw LoadError.unsafeAddress
        }
        let key = SHA256.hash(data: Data(source.rawValue.utf8)).map { String(format: "%02x", $0) }.joined()
        let url = baseURL.appending(path: "api/v1/articles/\(articleID)/images/\(key)")
        try Task.checkCancellation()
        if let image = cache.object(forKey: url as NSURL) { return image }
        try await acquireSlot()
        defer { releaseSlot() }
        try Task.checkCancellation()
        if let image = cache.object(forKey: url as NSURL) { return image }

        let data = try await download(url)
        try Task.checkCancellation()
        let image = try decode(data)
        cache.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
        return image
    }

    private func acquireSlot() async throws {
        if active < maximumConcurrent {
            active += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiting.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiting(id) }
        }
    }

    private func cancelWaiting(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func releaseSlot() {
        if waiting.isEmpty {
            active -= 1
        } else {
            waiting.removeFirst().continuation.resume()
        }
    }

    private func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpShouldHandleCookies = false
        request.setValue(Self.imageTypes.joined(separator: ", "), forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }

        guard let http = response as? HTTPURLResponse else { throw LoadError.unavailable }
        guard http.url == url, !(300..<400).contains(http.statusCode) else {
            throw LoadError.unsafeAddress
        }
        guard http.statusCode == 200 else { throw LoadError.unavailable }
        guard let mime = http.mimeType, Self.imageTypes.contains(mime.lowercased()) else {
            throw LoadError.unsupportedFormat
        }
        guard http.expectedContentLength <= Int64(maximumBytes) else { throw LoadError.tooLarge }
        var data = Data()
        if http.expectedContentLength > 0 {
            data.reserveCapacity(Int(http.expectedContentLength))
        }
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw LoadError.tooLarge }
            data.append(byte)
        }
        return data
    }

    private static let imageTypes: Set<String> = [
        "image/jpeg", "image/png", "image/webp", "image/avif", "image/gif",
    ]

    private func decode(_ data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData,
                                                       [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else {
            throw LoadError.unsupportedFormat
        }
        guard width <= 40_000_000 / height else { throw LoadError.tooLarge }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw LoadError.unsupportedFormat
        }
        return thumbnail
    }
}

private final class RejectImageRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
