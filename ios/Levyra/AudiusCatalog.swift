import Foundation

enum CatalogError: LocalizedError {
    case unavailable, invalidResponse, cannotPlay

    var errorDescription: String? {
        switch self {
        case .unavailable: return String(localized: "Audius is unavailable. Try again.")
        case .invalidResponse: return String(localized: "Audius returned music data that could not be read.")
        case .cannotPlay: return String(localized: "This track could not be played. Try the next track.")
        }
    }
}

private final class AudiusRedirects: NSObject, URLSessionTaskDelegate {
    static let streamStorage = "validator.eeba4a6ca56a0d87af802270217c2a51.r2.cloudflarestorage.com"

    static func allows(_ url: URL) -> Bool {
        guard url.scheme == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, let host = url.host?.lowercased() else { return false }
        if [
            "api.audius.co",
            "creatornode.audius.co",
            streamStorage,
            "validator.soundmaxx.xyz",
            "v.monophonic.digital",
            "audius.rickyrombo.com"
        ].contains(host) { return true }

        return host.range(
            of: #"^(audius-content-[0-9]+\.figment\.io|audius-creator-[0-9]+\.theblueprint\.xyz|val[0-9]+\.open-audio-validator\.com|cn[0-9]+\.mainnet\.audiusindex\.org|audius-[0-9]+\.staked\.cloud)$"#,
            options: .regularExpression
        ) != nil
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(request.url.map(Self.allows) == true ? request : nil)
    }
}

struct AudiusCatalog {
    private struct TrackPage: Decodable {
        let data: [CatalogTrack]
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 20
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: AudiusRedirects(), delegateQueue: nil)
    }()

    func discover(query: String) async throws -> [CatalogTrack] {
        let term = String(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        if term.isEmpty { return try await tracks(path: "/tracks/trending", items: []) }
        return try await tracks(path: "/tracks/search", items: [
            URLQueryItem(name: "query", value: term),
            URLQueryItem(name: "is_purchaseable", value: "false")
        ])
    }

    func related(genre: String, offset: Int) async throws -> [CatalogTrack] {
        try await tracks(path: "/tracks/trending", items: [
            URLQueryItem(name: "genre", value: genre),
            URLQueryItem(name: "offset", value: String(offset))
        ])
    }

    func stream(for track: CatalogTrack) async throws -> URL {
        guard track.isPlayable, CatalogTrack.isValidID(track.id) else { throw CatalogError.cannotPlay }
        var request = URLRequest(url: try endpoint("/tracks/\(track.id)/stream", items: []))
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        let (bytes, response) = try await Self.session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.statusCode == 206,
              http.mimeType == "audio/mpeg", let url = http.url, AudiusRedirects.allows(url),
              url.host?.lowercased() == AudiusRedirects.streamStorage
        else { throw CatalogError.cannotPlay }
        return url
    }

    func artwork(at url: URL) async throws -> Data {
        guard AudiusRedirects.allows(url) else { throw CatalogError.unavailable }
        return try await read(url, mimeTypes: ["image/jpeg", "image/png", "image/webp"], limit: 256 * 1024)
    }

    private func tracks(path: String, items: [URLQueryItem]) async throws -> [CatalogTrack] {
        let url = try endpoint(path, items: items + [URLQueryItem(name: "limit", value: String(RadioQueue.limit))])
        let data = try await read(url, mimeTypes: ["application/json"], limit: 1024 * 1024)
        do {
            return try JSONDecoder().decode(TrackPage.self, from: data).data
        } catch is DecodingError {
            throw CatalogError.invalidResponse
        }
    }

    private func read(_ url: URL, mimeTypes: Set<String>, limit: Int) async throws -> Data {
        let (bytes, response) = try await Self.session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let finalURL = http.url, AudiusRedirects.allows(finalURL),
              let mime = http.mimeType, mimeTypes.contains(mime), http.expectedContentLength <= Int64(limit)
        else {
            bytes.task.cancel()
            throw CatalogError.unavailable
        }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            if data.count == limit {
                bytes.task.cancel()
                throw CatalogError.unavailable
            }
            data.append(byte)
        }
        return data
    }

    private func endpoint(_ path: String, items: [URLQueryItem]) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.audius.co"
        components.path = "/v1" + path
        components.queryItems = items + [URLQueryItem(name: "app_name", value: "Levyra")]
        guard let url = components.url else { throw CatalogError.unavailable }
        return url
    }
}
