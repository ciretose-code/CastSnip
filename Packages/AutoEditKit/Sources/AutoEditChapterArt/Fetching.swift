import CryptoKit
import Foundation

/// The network seam: the app and CLI use `PoliteFetcher`; tests pass a fake.
public protocol HTTPFetching: Sendable {
    /// GET `url`; returns the body and response. Throws on transport errors and non-2xx statuses.
    func get(_ url: URL, accept: String) async throws -> (Data, HTTPURLResponse)
    /// POST JSON with extra headers (generation APIs). Returns the body and response whatever the status.
    func post(_ url: URL, headers: [String: String], body: Data) async throws -> (Data, HTTPURLResponse)
}

public enum FetchError: Error, LocalizedError, Equatable {
    case status(Int, URL)
    case tooLarge(URL)
    case notHTTP(URL)

    public var errorDescription: String? {
        switch self {
        case .status(let code, let url): "HTTP \(code) for \(url.host ?? url.absoluteString)"
        case .tooLarge(let url): "\(url.lastPathComponent) is too large to download"
        case .notHTTP(let url): "\(url.absoluteString) is not an HTTP response"
        }
    }
}

/// URLSession fetcher with a generic browser User-Agent, short timeouts, a size cap, and a small
/// on-disk cache (pages and images by URL hash, pruned oldest-first to `cacheLimit` bytes).
public final class PoliteFetcher: HTTPFetching, @unchecked Sendable {
    /// A plain Safari string: some publishers refuse unknown agents, and nothing here identifies the user.
    public static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
    public static let defaultCacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AutoEditChapterArt", isDirectory: true)

    let session: URLSession
    let cacheDirectory: URL?
    let cacheLimit: Int
    let maxBytes: Int
    let cacheLifetime: TimeInterval

    public init(cacheDirectory: URL? = PoliteFetcher.defaultCacheDirectory, cacheLimit: Int = 150_000_000,
                maxBytes: Int = 20_000_000, timeout: TimeInterval = 10, cacheLifetime: TimeInterval = 7 * 86_400) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 3
        config.httpMaximumConnectionsPerHost = 2
        config.httpAdditionalHeaders = ["User-Agent": Self.userAgent, "Accept-Language": "en-US,en;q=0.9"]
        config.urlCache = nil
        session = URLSession(configuration: config)
        self.cacheDirectory = cacheDirectory
        self.cacheLimit = cacheLimit
        self.maxBytes = maxBytes
        self.cacheLifetime = cacheLifetime
    }

    struct CachedMeta: Codable { var status: Int; var contentType: String?; var url: String }

    func cacheURL(for url: URL) -> URL? {
        guard let dir = cacheDirectory else { return nil }
        let hash = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(String(hash.prefix(40)))
    }

    public func get(_ url: URL, accept: String) async throws -> (Data, HTTPURLResponse) {
        let fm = FileManager.default
        if let c = cacheURL(for: url), let attrs = try? fm.attributesOfItem(atPath: c.path),
           let date = attrs[.modificationDate] as? Date, Date().timeIntervalSince(date) < cacheLifetime,
           let data = try? Data(contentsOf: c),
           let metaData = try? Data(contentsOf: c.appendingPathExtension("json")),
           let meta = try? JSONDecoder().decode(CachedMeta.self, from: metaData),
           let response = HTTPURLResponse(url: URL(string: meta.url) ?? url, statusCode: meta.status, httpVersion: nil,
                                          headerFields: meta.contentType.map { ["Content-Type": $0] }) {
            return (data, response)
        }
        var request = URLRequest(url: url)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw FetchError.notHTTP(url) }
        guard (200..<300).contains(http.statusCode) else { throw FetchError.status(http.statusCode, url) }
        guard data.count <= maxBytes else { throw FetchError.tooLarge(url) }
        if let c = cacheURL(for: url) {
            try? fm.createDirectory(at: c.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: c)
            let meta = CachedMeta(status: http.statusCode, contentType: http.value(forHTTPHeaderField: "Content-Type"),
                                  url: (http.url ?? url).absoluteString)
            try? JSONEncoder().encode(meta).write(to: c.appendingPathExtension("json"))
            pruneCache()
        }
        return (data, http)
    }

    public func post(_ url: URL, headers: [String: String], body: Data) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 180   // image generation takes tens of seconds
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw FetchError.notHTTP(url) }
        return (data, http)
    }

    /// Delete the oldest cache files until the directory is under `cacheLimit`.
    public func pruneCache() {
        guard let dir = cacheDirectory else { return }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return }
        var entries = files.compactMap { f -> (URL, Int, Date)? in
            guard let v = try? f.resourceValues(forKeys: Set(keys)) else { return nil }
            return (f, v.fileSize ?? 0, v.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.1 }
        guard total > cacheLimit else { return }
        entries.sort { $0.2 < $1.2 }
        for (f, size, _) in entries where total > cacheLimit {
            try? fm.removeItem(at: f)
            total -= size
        }
    }
}
