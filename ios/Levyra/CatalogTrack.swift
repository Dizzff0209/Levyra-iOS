import Foundation

struct CatalogTrack: Identifiable, Codable, Sendable {
    let id: String
    let title: String
    let artist: String
    let duration: Int?
    let artworkURL: URL?
    var album: String? = nil
    var musicStyle: String? = nil
    var musicStyleID: String? = nil

    static func isValidID(_ id: String) -> Bool {
        id.utf8.count == 11 && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}

struct MusicStyle: Identifiable, Hashable, Sendable {
    let title: String
    let id: String
}

struct ListeningEntry: Codable {
    let track: CatalogTrack
    let plays: Int
}

struct ListeningMix: Identifiable {
    let id: String
    let title: String
    let tracks: [CatalogTrack]
    let plays: Int
}

enum MusicTaste {
    private static let styles: [(String, [String])] = [
        ("Ballad", ["ballad"]), ("Acoustic", ["acoustic", "unplugged"]), ("Lo-fi", ["lo fi", "lofi"]),
        ("R&B", ["r b", "rnb", "rhythm and blues"]), ("Hip-hop", ["hip hop", "hiphop", "rap"]),
        ("EDM", ["edm", "electronic dance music", "vinahouse", "techno"]), ("Rock", ["rock", "metal"]),
        ("Jazz", ["jazz"]), ("Classical", ["classical", "nhạc cổ điển"]), ("Nhạc Trịnh", ["nhạc trịnh"]),
        ("Bolero", ["bolero"]), ("K-pop", ["k pop", "kpop"]), ("Pop", ["pop", "v pop", "vpop"])
    ]

    private static func normalized(_ value: String) -> String {
        value.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    private static func label(_ value: String) -> String? {
        let text = " \(normalized(value)) "
        return styles.first { _, terms in terms.contains { text.contains(" \($0) ") } }?.0
    }

    private static func style(_ track: CatalogTrack) -> String? {
        if let style = track.musicStyle, !style.isEmpty { return label(style) ?? style }
        return label("\(track.album ?? "") \(track.title)")
    }

    static func rank(_ tracks: [CatalogTrack], seed: CatalogTrack) -> [CatalogTrack] {
        let target = style(seed).map(normalized)
        let artists = Set(seed.artist.split(whereSeparator: { $0 == "," || $0 == ";" }).map { normalized(String($0)) })
        let album = normalized(seed.album ?? "")
        return tracks.enumerated().compactMap { index, track -> (Int, Int, CatalogTrack)? in
            if let target, style(track).map(normalized) != target { return nil }
            let sameArtist = track.artist.split(whereSeparator: { $0 == "," || $0 == ";" })
                .contains { artists.contains(normalized(String($0))) }
            let sameAlbum = !album.isEmpty && normalized(track.album ?? "") == album
            return ((sameArtist ? 2 : 0) + (sameAlbum ? 1 : 0), index, track)
        }.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 > $1.0 }.map { $0.2 }
    }

    static func mixes(_ entries: [ListeningEntry]) -> [ListeningMix] {
        let styled = entries.compactMap { entry in style(entry.track).map { ($0, entry) } }
        let grouped = Dictionary(grouping: styled) { normalized($0.0) }
        let mixes: [ListeningMix] = grouped.compactMap { key, entries in
            guard let title = entries.first?.0, entries.count >= 2 else { return nil }
            let plays = entries.reduce(0) { $0 + $1.1.plays }
            guard plays >= 3 else { return nil }
            let tracks = entries.enumerated().sorted {
                $0.element.1.plays == $1.element.1.plays ? $0.offset < $1.offset : $0.element.1.plays > $1.element.1.plays
            }.prefix(30).map { $0.element.1.track }
            return ListeningMix(id: key, title: title, tracks: tracks, plays: plays)
        }
        return Array(mixes.sorted { $0.plays == $1.plays ? $0.id < $1.id : $0.plays > $1.plays }.prefix(8))
    }
}

struct RadioQueue {
    private(set) var current: CatalogTrack?
    private(set) var upcoming: [CatalogTrack] = []
    private(set) var history: [CatalogTrack] = []
    static let limit = 60

    mutating func select(_ track: CatalogTrack) {
        current = track
        upcoming.removeAll()
        history.removeAll()
    }

    mutating func append(_ tracks: [CatalogTrack], seed: CatalogTrack) {
        var seen = Set((history + upcoming + [seed]).map(\.id))
        if let current { seen.insert(current.id) }
        let fresh = tracks.filter { seen.insert($0.id).inserted }
        upcoming.append(contentsOf: fresh.prefix(Self.limit - upcoming.count))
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

    mutating func removeUpcoming(except playlistIDs: Set<String> = []) {
        upcoming.removeAll { !playlistIDs.contains($0.id) }
    }
}
