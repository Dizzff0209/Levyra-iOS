import Foundation

enum CatalogError: LocalizedError {
    case unavailable, invalidResponse, cannotPlay

    var errorDescription: String? {
        switch self {
        case .unavailable: return String(localized: "YouTube Music is unavailable. Try again.")
        case .invalidResponse: return String(localized: "YouTube Music returned data that could not be read.")
        case .cannotPlay: return String(localized: "No compatible audio stream was available for this track.")
        }
    }
}

private final class YouTubeRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let origin = task.originalRequest?.url, let destination = request.url else {
            completionHandler(nil)
            return
        }
        let allowed: Bool
        if YouTubeMusicMetadata.isStreamURL(origin) {
            allowed = YouTubeMusicMetadata.isStreamURL(destination)
        } else if YouTubeMusicMetadata.isArtworkURL(origin) {
            allowed = YouTubeMusicMetadata.isArtworkURL(destination)
        } else {
            allowed = false
        }
        completionHandler(allowed ? request : nil)
    }
}

actor YouTubeMusicCatalog {
    private static let musicAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36"
    private static let musicVersion = "1.20260804.16.00"
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 20
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: YouTubeRedirects(), delegateQueue: nil)
    }()

    private var visitor: (value: String, expires: Date)?
    private var styleCache: [String: (tracks: [CatalogTrack], date: Date)] = [:]

    func discover(query: String) async throws -> [CatalogTrack] {
        let term = String(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        let response: YouTubeObject
        if term.isEmpty {
            response = try await musicRequest("browse", body: ["browseId": "FEmusic_home"])
        } else {
            response = try await musicRequest("search", body: [
                "query": term, "params": "EgWKAQIIAWoMEA4QChADEAQQCRAF"
            ])
        }
        return Array(YouTubeMusicMetadata.tracks(in: response).prefix(40))
    }

    func musicStyles() async throws -> [MusicStyle] {
        let response = try await musicRequest("browse", body: ["browseId": "FEmusic_moods_and_genres"])
        return YouTubeMusicMetadata.styles(in: response)
    }

    func discover(style: MusicStyle) async throws -> [CatalogTrack] {
        if let cached = styleCache[style.id], Date().timeIntervalSince(cached.date) < 15 * 60 {
            return cached.tracks
        }
        let response = try await musicRequest("browse", body: [
            "browseId": "FEmusic_moods_and_genres_category", "params": style.id
        ])
        var tracks: [CatalogTrack] = []
        var seen = Set<String>()
        let playlists = YouTubeMusicMetadata.playlistIDs(in: response).prefix(2)
        for id in playlists {
            try Task.checkCancellation()
            do {
                let playlist = try await musicRequest("browse", body: ["browseId": id])
                for var track in YouTubeMusicMetadata.tracks(in: playlist) where seen.insert(track.id).inserted {
                    track.musicStyle = style.title
                    track.musicStyleID = style.id
                    tracks.append(track)
                }
                if tracks.count >= 40 { break }
            } catch {
                try Task.checkCancellation()
                if tracks.isEmpty && id == playlists.last { throw error }
            }
        }
        let result = Array(tracks.prefix(40))
        if !result.isEmpty {
            styleCache[style.id] = (result, Date())
            if styleCache.count > 6, let oldest = styleCache.min(by: { $0.value.date < $1.value.date })?.key {
                styleCache.removeValue(forKey: oldest)
            }
        }
        return result
    }

    func related(seed: CatalogTrack, continuation: String?) async throws -> YouTubeRadioPage {
        guard CatalogTrack.isValidID(seed.id) else { throw CatalogError.invalidResponse }
        let paging = continuation.map {
            [URLQueryItem(name: "ctoken", value: $0), URLQueryItem(name: "continuation", value: $0)]
        } ?? []
        let response = try await musicRequest("next", body: [
            "videoId": seed.id, "playlistId": "RDAMVM\(seed.id)", "params": "wAEB",
            "enablePersistentPlaylistPanel": true, "isAudioOnly": true,
            "tunerSettingValue": "AUTOMIX_SETTING_NORMAL"
        ], query: paging)
        return YouTubeMusicMetadata.radio(in: response)
    }

    func stream(for track: CatalogTrack) async throws -> URL {
        guard CatalogTrack.isValidID(track.id) else { throw CatalogError.cannotPlay }
        var identity = client(name: "VISIONOS", version: "1.04", platform: "MOBILE")
        identity["deviceMake"] = "Apple"
        identity["deviceModel"] = "RealityDevice17,1"
        identity["osName"] = "visionOS"
        identity["osVersion"] = "26.6.0.23O770"
        identity["clientScreen"] = "WATCH"
        identity["utcOffsetMinutes"] = 0
        identity["timeZone"] = "UTC"
        let origin = "https://www.youtube.com"
        let country = identity["gl"] as? String ?? "US"
        let agent = "com.google.visionos.youtube/1.04(RealityDevice17,1; U; CPU visionOS 26_6_0 like Mac OS X; \(country))"
        var headers = [
            "User-Agent": agent, "X-Youtube-Client-Name": "101", "X-Youtube-Client-Version": "1.04",
            "Origin": origin, "Referer": "\(origin)/watch?v=\(track.id)"
        ]
        if let visitor = try await visitorData(identity: identity, headers: headers) {
            identity["visitorData"] = visitor
            headers["X-Goog-Visitor-Id"] = visitor
        }
        let response = try await post(host: "www.youtube.com", path: "player", body: [
            "context": ["client": identity], "videoId": track.id,
            "playbackContext": ["contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]]
        ], headers: headers)

        for format in YouTubeMusicMetadata.mp4Formats(in: response).prefix(2) {
            let length = format.contentLength
            let beginning = 0..<min(length, 1024)
            let tail = max(0, length - 8192)..<length
            do {
                guard try await probe(format.url, range: beginning, length: length),
                      try await probe(format.url, range: tail, length: length) else { continue }
                return format.url
            } catch {
                try Task.checkCancellation()
            }
        }
        throw CatalogError.cannotPlay
    }

    static func artwork(at url: URL) async throws -> Data {
        guard YouTubeMusicMetadata.isArtworkURL(url) else { throw CatalogError.unavailable }
        return try await read(URLRequest(url: url), limit: 256 * 1024,
                              mimeTypes: ["image/jpeg", "image/png", "image/webp"])
    }

    private func visitorData(identity: YouTubeObject, headers: [String: String]) async throws -> String? {
        if let visitor, visitor.expires > Date() { return visitor.value }
        do {
            let response = try await post(host: "www.youtube.com", path: "visitor_id",
                                          body: ["context": ["client": identity]], headers: headers)
            guard let value = YouTubeMusicMetadata.at(response, "responseContext")?["visitorData"] as? String,
                  !value.isEmpty, value.utf8.count <= 1024,
                  value.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
            visitor = (value, Date().addingTimeInterval(3600))
            return value
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    private func musicRequest(
        _ path: String, body: YouTubeObject, query: [URLQueryItem] = []
    ) async throws -> YouTubeObject {
        var payload = body
        payload["context"] = ["client": client(name: "WEB_REMIX", version: Self.musicVersion, platform: "DESKTOP")]
        return try await post(host: "music.youtube.com", path: path, body: payload, headers: [
            "User-Agent": Self.musicAgent, "X-Youtube-Client-Name": "67", "X-Youtube-Client-Version": Self.musicVersion,
            "Origin": "https://music.youtube.com", "Referer": "https://music.youtube.com/"
        ], query: query)
    }

    private func client(name: String, version: String, platform: String) -> YouTubeObject {
        let locale = Locale.current
        return [
            "clientName": name, "clientVersion": version, "platform": platform,
            "hl": locale.language.languageCode?.identifier ?? "en",
            "gl": locale.region?.identifier ?? "US"
        ]
    }

    private func post(
        host: String, path: String, body: YouTubeObject, headers: [String: String], query: [URLQueryItem] = []
    ) async throws -> YouTubeObject {
        var endpoint = URLComponents()
        endpoint.scheme = "https"
        endpoint.host = host
        endpoint.path = "/youtubei/v1/\(path)"
        endpoint.queryItems = [URLQueryItem(name: "prettyPrint", value: "false")] + query
        guard let url = endpoint.url else { throw CatalogError.unavailable }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let limit = path == "visitor_id" ? 64 * 1024 : 2 * 1024 * 1024
        let data = try await Self.read(request, limit: limit, mimeTypes: ["application/json"])
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? YouTubeObject else {
            throw CatalogError.invalidResponse
        }
        return json
    }

    private func probe(_ url: URL, range: Range<Int>, length: Int) async throws -> Bool {
        var request = URLRequest(url: url, timeoutInterval: 5)
        let requested = "\(range.lowerBound)-\(range.upperBound - 1)"
        request.setValue("bytes=\(requested)", forHTTPHeaderField: "Range")
        let (bytes, response) = try await Self.session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.statusCode == 206,
              http.mimeType == "audio/mp4", let finalURL = http.url,
              YouTubeMusicMetadata.isStreamURL(finalURL) else { return false }
        return http.value(forHTTPHeaderField: "Content-Range") == "bytes \(requested)/\(length)"
    }

    private static func read(_ request: URLRequest, limit: Int, mimeTypes: Set<String>) async throws -> Data {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let mimeType = http.mimeType, mimeTypes.contains(mimeType), http.expectedContentLength <= Int64(limit)
        else { throw CatalogError.unavailable }
        var result = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard result.count < limit else { throw CatalogError.invalidResponse }
            result.append(byte)
        }
        return result
    }
}
