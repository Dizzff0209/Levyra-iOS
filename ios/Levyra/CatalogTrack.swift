import Foundation

struct CatalogTrack: Decodable, Identifiable, Sendable {
    let id: String
    let title: String
    let genre: String?
    let mood: String?
    let duration: Int
    let artist: String
    let artworkURL: URL?
    let isPlayable: Bool

    private enum CodingKeys: String, CodingKey {
        case id, title, genre, mood, duration, user, artwork
        case isStreamable = "is_streamable"
        case isStreamGated = "is_stream_gated"
        case isUnlisted = "is_unlisted"
        case isDelete = "is_delete"
        case streamConditions = "stream_conditions"
    }

    private struct Artist: Decodable {
        let name: String
    }

    private struct Artwork: Decodable {
        let thumbnail: String?

        private enum CodingKeys: String, CodingKey {
            case thumbnail = "150x150"
        }
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        title = try fields.decode(String.self, forKey: .title)
        genre = try fields.decodeIfPresent(String.self, forKey: .genre)
        mood = try fields.decodeIfPresent(String.self, forKey: .mood)
        duration = try fields.decode(Int.self, forKey: .duration)
        artist = try fields.decode(Artist.self, forKey: .user).name
        let artwork = try? fields.decode(Artwork.self, forKey: .artwork)
        artworkURL = artwork.flatMap { $0.thumbnail }.flatMap { URL(string: $0) }
        let streamable = try fields.decodeIfPresent(Bool.self, forKey: .isStreamable)
        let gated = try fields.decodeIfPresent(Bool.self, forKey: .isStreamGated)
        let unlisted = try fields.decodeIfPresent(Bool.self, forKey: .isUnlisted)
        let deleted = try fields.decodeIfPresent(Bool.self, forKey: .isDelete)
        let hasConditions: Bool
        if fields.contains(.streamConditions) {
            hasConditions = try fields.decodeNil(forKey: .streamConditions) == false
        } else {
            hasConditions = false
        }
        isPlayable = streamable == true && gated != true && unlisted != true && deleted != true
            && !hasConditions && duration > 0 && Self.isValidID(id)
            && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 32 && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
    }
}

struct RadioQueue {
    private(set) var current: CatalogTrack?
    private(set) var upcoming: [CatalogTrack] = []
    private(set) var history: [CatalogTrack] = []
    static let limit = 24

    mutating func select(_ track: CatalogTrack) {
        current = track
        upcoming.removeAll()
        history.removeAll()
    }

    mutating func append(_ tracks: [CatalogTrack], matching seed: CatalogTrack) {
        guard let genre = seed.genre, !genre.isEmpty else { return }
        var seen = Set((history + upcoming + [seed]).map(\.id))
        if let current { seen.insert(current.id) }
        let matches = tracks.filter {
            $0.isPlayable && $0.genre == genre && seen.insert($0.id).inserted
        }
        let mood = seed.mood
        let ordered = matches.filter { $0.mood == mood && mood != nil }
            + matches.filter { $0.mood != mood || mood == nil }
        upcoming.append(contentsOf: ordered.prefix(Self.limit - upcoming.count))
    }

    mutating func advance() -> CatalogTrack? {
        guard let next = upcoming.first else { return nil }
        return chooseUpcoming(id: next.id)
    }

    mutating func chooseUpcoming(id: String) -> CatalogTrack? {
        guard let index = upcoming.firstIndex(where: { $0.id == id }) else { return nil }
        let next = upcoming[index]
        if let current { history.append(current) }
        history.append(contentsOf: upcoming.prefix(index))
        if history.count > Self.limit * 4 { history.removeFirst(history.count - Self.limit * 4) }
        upcoming.removeFirst(index + 1)
        current = next
        return next
    }

    mutating func rewind() -> CatalogTrack? {
        guard let previous = history.popLast() else { return nil }
        if let current {
            if upcoming.count == Self.limit { upcoming.removeLast() }
            upcoming.insert(current, at: 0)
        }
        current = previous
        return previous
    }

    mutating func removeUpcoming() { upcoming.removeAll() }
}
