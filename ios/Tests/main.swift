import Foundation

let seedID = "9IbuIl0_NWw"
let firstID = "4RzTAS6njw4"
let secondID = "FpL-aKcV940"
let unavailableID = "TYrtUXcAI1k"

func text(_ value: String) -> YouTubeObject { ["runs": [["text": value]]] }

let searchRow: YouTubeObject = [
    "playlistItemData": ["videoId": seedID],
    "flexColumns": [
        ["musicResponsiveListItemFlexColumnRenderer": ["text": text("Từng Là")]],
        ["musicResponsiveListItemFlexColumnRenderer": [
            "text": ["runs": [["text": "Vũ Cát Tường"], ["text": " • "], ["text": "4:13"]]]
        ]]
    ],
    "thumbnail": ["musicThumbnailRenderer": [
        "thumbnail": ["thumbnails": [["url": "https://i.ytimg.com/artwork.jpg"]]]
    ]]
]
let search = YouTubeMusicMetadata.tracks(in: [
    "contents": [["musicResponsiveListItemRenderer": searchRow], ["musicResponsiveListItemRenderer": searchRow]]
])
precondition(search.map(\.id) == [seedID])
let seed = search[0]
precondition(seed.title == "Từng Là" && seed.artist == "Vũ Cát Tường" && seed.duration == 253)
precondition(seed.artworkURL?.host == "i.ytimg.com")
precondition(!CatalogTrack.isValidID("foo/.."))

func radioRow(_ id: String) -> YouTubeObject {
    ["videoId": id, "title": text("Track"), "shortBylineText": text("Artist"), "lengthText": text("3:25")]
}

var unavailable = radioRow(unavailableID)
unavailable["unplayableText"] = text("Unavailable")
let firstPage = YouTubeMusicMetadata.radio(in: ["contents": ["playlistPanelRenderer": [
    "contents": [
        ["playlistPanelVideoRenderer": radioRow(seedID)],
        ["playlistPanelVideoRenderer": unavailable],
        ["playlistPanelVideoWrapperRenderer": ["primaryRenderer": [
            "playlistPanelVideoRenderer": radioRow(firstID)
        ]]],
        ["playlistPanelVideoRenderer": radioRow(firstID)]
    ],
    "continuations": [["nextRadioContinuationData": ["continuation": "next-page"]]]
]]])
precondition(firstPage.tracks.map(\.id) == [seedID, firstID] && firstPage.continuation == "next-page")
precondition(firstPage.tracks.last?.duration == 205)

let secondPage = YouTubeMusicMetadata.radio(in: ["continuationContents": ["playlistPanelContinuation": [
    "contents": [
        ["playlistPanelVideoRenderer": radioRow(firstID)],
        ["playlistPanelVideoRenderer": radioRow(secondID)]
    ]
]]])
precondition(secondPage.tracks.map(\.id) == [firstID, secondID] && secondPage.continuation == nil)
var queue = RadioQueue()
queue.select(seed)
queue.append(firstPage.tracks, seed: seed)
queue.append(secondPage.tracks, seed: seed)
precondition(queue.upcoming.map(\.id) == [firstID, secondID])
precondition(queue.advance()?.id == firstID)
precondition(queue.rewind()?.id == seedID)
precondition(queue.chooseUpcoming(id: secondID)?.id == secondID)
precondition(queue.rewind()?.id == firstID)
queue.select(seed)
precondition(queue.current?.id == seedID && queue.upcoming.isEmpty && queue.history.isEmpty)

func format(_ url: String, _ bitrate: Int, mime: String = "audio/mp4; codecs=\"mp4a.40.2\"") -> YouTubeObject {
    ["url": url, "bitrate": bitrate, "mimeType": mime, "contentLength": "10000"]
}

let formats = YouTubeMusicMetadata.mp4Formats(in: [
    "playabilityStatus": ["status": "OK"],
    "streamingData": ["adaptiveFormats": [
        format("https://r1.googlevideo.com/play?itag=139", 48000),
        format("https://r2.googlevideo.com/play?itag=140", 128000),
        format("https://googlevideo.com.evil.example/play", 512000),
        format("https://r2.googlevideo.com/play?n=throttled", 512000),
        format("https://r2.googlevideo.com/play", 64000, mime: "audio/webm; codecs=\"opus\"")
    ]]
])
precondition(formats.map(\.bitrate) == [128000, 48000])
precondition(formats.map(\.contentLength) == [10000, 10000])
print("PASS: YouTube Music search, radio, queue navigation and compatible audio selection")

let sampleRate = 48_000
let reverb = HallReverb(sampleRate: Double(sampleRate))
var impulse = [Float](repeating: 0, count: sampleRate * 2)
impulse[0] = 1
impulse.withUnsafeMutableBufferPointer {
    reverb.process($0.baseAddress!, count: $0.count, stride: 1)
}
precondition(abs(impulse[0] - 0.83) < 0.001)
precondition(impulse[(sampleRate / 5)..<sampleRate].contains { abs($0) > 0.0001 })
precondition(impulse.allSatisfy { $0.isFinite && abs($0) <= 1 })

reverb.reset()
var stereo = [Float](repeating: 0, count: sampleRate)
for index in stride(from: 1, to: stereo.count, by: 2) { stereo[index] = 0.25 }
stereo.withUnsafeMutableBufferPointer {
    reverb.process($0.baseAddress!, count: $0.count / 2, stride: 2)
}
precondition(stereo.enumerated().allSatisfy { index, sample in sample == (index.isMultiple(of: 2) ? 0 : 0.25) })
print("PASS: concert hall impulse, bounded output and channel isolation")

var balladSeed = seed
balladSeed.musicStyle = "Ballad"
var otherColor = firstPage.tracks.last!
otherColor.musicStyle = "Rock"
var similar = secondPage.tracks.last!
similar.album = "Pop Ballad"
precondition(MusicTaste.rank([otherColor, similar], seed: balladSeed).map(\.id) == [similar.id])
let tasteMixes = MusicTaste.mixes([
    ListeningEntry(track: similar, plays: 1),
    ListeningEntry(track: otherColor, plays: 8),
    ListeningEntry(track: balladSeed, plays: 3)
])
precondition(tasteMixes.map(\.title) == ["Ballad"])
precondition(tasteMixes[0].tracks.map(\.id) == [balladSeed.id, similar.id])
print("PASS: strict style recommendations and listening mixes")
