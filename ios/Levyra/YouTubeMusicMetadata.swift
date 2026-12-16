import Foundation

typealias YouTubeObject = [String: Any]

struct YouTubeRadioPage: Sendable {
    let tracks: [CatalogTrack]
    let continuation: String?
}

struct YouTubeAudioFormat: Equatable {
    let url: URL
    let bitrate: Int
    let contentLength: Int
}

enum YouTubeMusicMetadata {
    static func styles(in response: YouTubeObject) -> [MusicStyle] {
        var seen = Set<String>()
        return renderers(named: "musicNavigationButtonRenderer", in: response).compactMap { button in
            let endpoint = at(button, "clickCommand", "browseEndpoint") ?? at(button, "navigationEndpoint", "browseEndpoint")
            let title = joined(runs(at(button, "buttonText") ?? at(button, "title")))
            guard endpoint?["browseId"] as? String == "FEmusic_moods_and_genres_category",
                  let params = endpoint?["params"] as? String, !params.isEmpty, params.count <= 1024,
                  !title.isEmpty, seen.insert(params).inserted else { return nil }
            return MusicStyle(title: title, id: params)
        }
    }

    static func playlistIDs(in response: YouTubeObject) -> [String] {
        var seen = Set<String>()
        return renderers(named: "musicTwoRowItemRenderer", in: response).compactMap { card in
            let watch = at(card, "navigationEndpoint", "watchEndpoint")?["playlistId"] as? String
            let browse = at(card, "navigationEndpoint", "browseEndpoint")?["browseId"] as? String
            guard let id = watch ?? browse, id.range(of: "^[A-Za-z0-9_-]{12,128}$", options: .regularExpression) != nil else { return nil }
            let browseID = id.hasPrefix("VL") ? id : "VL\(id)"
            guard watch != nil || id.hasPrefix("VL"), seen.insert(browseID).inserted else { return nil }
            return browseID
        }
    }
    static func tracks(in response: YouTubeObject) -> [CatalogTrack] {
        let wrappers = renderers(named: "musicResponsiveListItemRenderer", in: response)
        let cards = renderers(named: "musicTwoRowItemRenderer", in: response)
        return distinct(wrappers.compactMap(searchTrack) + cards.compactMap(homeTrack))
    }

    static func radio(in response: YouTubeObject) -> YouTubeRadioPage {
        let panel = at(response, "continuationContents", "playlistPanelContinuation")
            ?? renderers(named: "playlistPanelRenderer", in: response).first
        guard let panel else { return YouTubeRadioPage(tracks: [], continuation: nil) }
        let items = panel["contents"] as? [YouTubeObject] ?? []
        let tracks = items.compactMap { item in
            (item["playlistPanelVideoRenderer"] as? YouTubeObject
                ?? at(item, "playlistPanelVideoWrapperRenderer", "primaryRenderer", "playlistPanelVideoRenderer"))
                .flatMap(radioTrack)
        }
        let continuations = panel["continuations"] as? [YouTubeObject] ?? []
        let continuation = continuations.lazy.compactMap {
            (at($0, "nextRadioContinuationData")?["continuation"] as? String)
                ?? (at($0, "nextContinuationData")?["continuation"] as? String)
        }.first
        return YouTubeRadioPage(tracks: distinct(tracks), continuation: continuation)
    }

    static func mp4Formats(in response: YouTubeObject) -> [YouTubeAudioFormat] {
        guard at(response, "playabilityStatus")?["status"] as? String == "OK",
              let formats = at(response, "streamingData")?["adaptiveFormats"] as? [YouTubeObject]
        else { return [] }
        return formats.compactMap { format -> YouTubeAudioFormat? in
            guard (format["mimeType"] as? String)?.hasPrefix("audio/mp4;") == true,
                  let rawURL = format["url"] as? String, let url = URL(string: rawURL),
                  isStreamURL(url),
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  components.queryItems?.contains(where: { $0.name == "n" }) != true,
                  let lengthText = format["contentLength"] as? String,
                  let length = Int(lengthText), length > 0 else { return nil }
            let bitrate = format["averageBitrate"] as? Int ?? format["bitrate"] as? Int ?? 0
            return YouTubeAudioFormat(url: url, bitrate: bitrate, contentLength: length)
        }.sorted { $0.bitrate > $1.bitrate }
    }

    static func isStreamURL(_ url: URL) -> Bool {
        secureHost(url)?.hasSuffix(".googlevideo.com") == true
    }

    static func isArtworkURL(_ url: URL) -> Bool {
        guard let host = secureHost(url) else { return false }
        return host.hasSuffix(".ytimg.com") || host.hasSuffix(".ggpht.com")
            || host == "yt3.googleusercontent.com"
            || host.range(of: #"^lh[0-9]+\.googleusercontent\.com$"#, options: .regularExpression) != nil
    }

    static func secureHost(_ url: URL) -> String? {
        guard url.scheme == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil else { return nil }
        return url.host?.lowercased()
    }

    static func at(_ root: YouTubeObject, _ keys: String...) -> YouTubeObject? {
        keys.reduce(Optional(root)) { object, key in object?[key] as? YouTubeObject }
    }

    private static func searchTrack(_ item: YouTubeObject) -> CatalogTrack? {
        let columns = item["flexColumns"] as? [YouTubeObject] ?? []
        let fields = columns.map {
            runs(at($0, "musicResponsiveListItemFlexColumnRenderer", "text"))
        }
        return makeTrack(
            id: at(item, "playlistItemData")?["videoId"] as? String,
            title: joined(fields.first ?? []),
            metadata: fields.dropFirst().flatMap { $0 },
            duration: nil,
            thumbnail: at(item, "thumbnail", "musicThumbnailRenderer", "thumbnail")
        )
    }

    private static func homeTrack(_ item: YouTubeObject) -> CatalogTrack? {
        makeTrack(
            id: at(item, "navigationEndpoint", "watchEndpoint")?["videoId"] as? String,
            title: joined(runs(item["title"] as? YouTubeObject)),
            metadata: runs(item["subtitle"] as? YouTubeObject),
            duration: nil,
            thumbnail: at(item, "thumbnailRenderer", "musicThumbnailRenderer", "thumbnail")
        )
    }

    private static func radioTrack(_ item: YouTubeObject) -> CatalogTrack? {
        guard item["unplayableText"] == nil else { return nil }
        let credits = runs(item["longBylineText"] as? YouTubeObject)
        return makeTrack(
            id: item["videoId"] as? String,
            title: joined(runs(item["title"] as? YouTubeObject)),
            metadata: credits.isEmpty ? runs(item["shortBylineText"] as? YouTubeObject) : credits,
            duration: seconds(joined(runs(item["lengthText"] as? YouTubeObject))),
            thumbnail: item["thumbnail"] as? YouTubeObject
        )
    }

    private static func makeTrack(
        id: String?, title: String, metadata: [YouTubeObject], duration: Int?, thumbnail: YouTubeObject?
    ) -> CatalogTrack? {
        guard let id, CatalogTrack.isValidID(id), !title.isEmpty else { return nil }
        let credits = metadata.compactMap { run -> (String, String)? in
            let browse = at(run, "navigationEndpoint", "browseEndpoint")
            let page = browse.flatMap {
                at($0, "browseEndpointContextSupportedConfigs", "browseEndpointContextMusicConfig")
            }
            guard let type = page?["pageType"] as? String, let text = run["text"] as? String else { return nil }
            return (type, text)
        }
        let artistNames = credits.filter { $0.0.hasSuffix("_ARTIST") || $0.0.hasSuffix("_USER_CHANNEL") }.map { $0.1 }
        let texts = metadata.compactMap { $0["text"] as? String }
        let artist = artistNames.isEmpty
            ? texts.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.contains("•") && seconds($0) == nil }) ?? ""
            : artistNames.joined(separator: ", ")
        let thumbnails = thumbnail?["thumbnails"] as? [YouTubeObject] ?? []
        let artwork = thumbnails.lazy.compactMap { $0["url"] as? String }
            .compactMap { URL(string: $0) }.first(where: isArtworkURL)
        return CatalogTrack(id: id, title: title, artist: artist,
                            duration: duration ?? texts.compactMap(seconds).last, artworkURL: artwork,
                            album: credits.first { $0.0.hasSuffix("_ALBUM") }?.1)
    }

    private static func seconds(_ text: String) -> Int? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        let values = parts.compactMap { Int($0) }
        guard (2...3).contains(parts.count), parts.count == values.count,
              values.allSatisfy({ (0..<1000).contains($0) }),
              values.dropFirst().allSatisfy({ (0..<60).contains($0) }) else { return nil }
        return values.reduce(0) { $0 * 60 + $1 }
    }

    private static func runs(_ text: YouTubeObject?) -> [YouTubeObject] {
        text?["runs"] as? [YouTubeObject] ?? []
    }

    private static func joined(_ items: [YouTubeObject]) -> String {
        items.compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func distinct(_ items: [CatalogTrack]) -> [CatalogTrack] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }

    private static func renderers(named name: String, in value: Any, depth: Int = 0) -> [YouTubeObject] {
        guard depth < 40 else { return [] }
        if let dictionary = value as? YouTubeObject {
            if let renderer = dictionary[name] as? YouTubeObject { return [renderer] }
            return dictionary.values.flatMap { renderers(named: name, in: $0, depth: depth + 1) }
        }
        if let array = value as? [Any] {
            return array.flatMap { renderers(named: name, in: $0, depth: depth + 1) }
        }
        return []
    }
}
