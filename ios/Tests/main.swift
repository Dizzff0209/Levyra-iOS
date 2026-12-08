import Foundation

func track(_ id: String, genre: String = "Electronic", mood: String = "Cool",
           gated: Bool = false, conditions: Bool = false) throws -> CatalogTrack {
    let payload = """
    {
      "id": "\(id)", "title": "Track", "user": { "name": "Artist" },
      "genre": "\(genre)", "mood": "\(mood)", "duration": 180, "is_streamable": true,
      "artwork": { "150x150": "https://creatornode.audius.co/artwork.jpg", "480x480": null, "mirrors": ["https://creatornode.audius.co"] },
      "is_stream_gated": \(gated), "stream_conditions": \(conditions ? "{}" : "null")
    }
    """
    return try JSONDecoder().decode(CatalogTrack.self, from: Data(payload.utf8))
}

let seed = try track("A1")
precondition(seed.artworkURL?.absoluteString == "https://creatornode.audius.co/artwork.jpg")
let genreMatch = try track("B2", mood: "Lively")
let closeMatch = try track("C3")
let different = try track("D4", genre: "Rock")
let gated = try track("E5", gated: true)
let restricted = try track("F6", conditions: true)
precondition(!gated.isPlayable && !restricted.isPlayable)
precondition(!CatalogTrack.isValidID("foo/.."))

var queue = RadioQueue()
queue.select(seed)
queue.append([seed, genreMatch, closeMatch, different, closeMatch, gated, restricted], matching: seed)
precondition(queue.upcoming.map(\.id) == ["C3", "B2"])
precondition(queue.advance()?.id == "C3")
queue.append([seed, closeMatch, genreMatch], matching: seed)
precondition(queue.upcoming.map(\.id) == ["B2"])
precondition(queue.rewind()?.id == "A1")
precondition(queue.chooseUpcoming(id: "B2")?.id == "B2")
precondition(queue.rewind()?.id == "C3")
queue.select(different)
precondition(queue.current?.id == "D4" && queue.upcoming.isEmpty && queue.history.isEmpty)
print("PASS: catalog filtering, matching, ordering, deduplication and queue navigation")
