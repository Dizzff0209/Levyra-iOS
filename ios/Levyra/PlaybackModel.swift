import AVFoundation
import Combine
import Foundation
import MediaPlayer

@MainActor
final class PlaybackModel: ObservableObject {
    @Published private(set) var tracks: [CatalogTrack] = []
    @Published private(set) var queue = RadioQueue()
    @Published private(set) var loadingCatalog = false
    @Published private(set) var loadingTrack = false
    @Published private(set) var loadingRadio = false
    @Published private(set) var wantsPlayback = false
    @Published private(set) var radioEnabled = UserDefaults.standard.object(forKey: "songRadioEnabled") as? Bool ?? true
    @Published private(set) var hallEnabled = UserDefaults.standard.bool(forKey: "concertHallEnabled")
    @Published private(set) var hallUnavailable = false
    @Published private(set) var catalogError: String?
    @Published private(set) var playbackError: String?
    @Published private(set) var radioError: String?
    @Published private(set) var listeningMixes: [ListeningMix] = []

    private let catalog = YouTubeMusicCatalog()
    private let player = AVPlayer()
    private var listeningHistory: [ListeningEntry] = []
    private var listeningObserver: Any?
    private var listeningSeconds = 0.0
    private var listeningPosition: Double?
    private var recordedListening = false
    private var playlistIDs: Set<String> = []
    private var loadTask: Task<Void, Never>?
    private var hallTask: Task<Void, Never>?
    private var radioTask: Task<Void, Never>?
    private var loadID = UUID()
    private var radioID = UUID()
    private var catalogID = UUID()
    private var seed: CatalogTrack?
    private var radioContinuation: String?
    private var radioExhausted = false
    private var advanceAfterRadio = false
    private var itemObservers: [NSObjectProtocol] = []
    private var itemStatus: NSKeyValueObservation?
    private var interruptionObserver: NSObjectProtocol?
    private var resumeAfterInterruption = false
    private var remoteCommands: [(MPRemoteCommand, Any)] = []

    init() {
        if let history = UserDefaults.standard.data(forKey: "listeningHistory"),
           let decoded = try? JSONDecoder().decode([ListeningEntry].self, from: history) {
            listeningHistory = Array(decoded.prefix(200))
            listeningMixes = MusicTaste.mixes(listeningHistory)
        }
        listeningObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main) {
            [weak self] time in
            let seconds = time.seconds
            Task { @MainActor [weak self] in self?.recordListening(at: seconds) }
        }
        let commands = MPRemoteCommandCenter.shared()
        remoteCommands = [
            addCommand(commands.playCommand, action: { $0.resume() }),
            addCommand(commands.pauseCommand, action: { $0.pause() }),
            addCommand(commands.togglePlayPauseCommand, action: { $0.toggle() }),
            addCommand(commands.nextTrackCommand, action: { $0.next() }),
            addCommand(commands.previousTrackCommand, action: { $0.previous() })
        ]
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] notification in
            let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let flags = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in self?.handleInterruption(type: type, flags: flags) }
        }
        publishNowPlaying()
    }

    deinit {
        if let listeningObserver { player.removeTimeObserver(listeningObserver) }
        loadTask?.cancel()
        hallTask?.cancel()
        radioTask?.cancel()
        itemObservers.forEach { NotificationCenter.default.removeObserver($0) }
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        for (command, token) in remoteCommands { command.removeTarget(token) }
    }

    var canGoNext: Bool {
        !queue.upcoming.isEmpty || (radioEnabled && !radioExhausted && seed != nil)
    }

    func search(_ query: String) async {
        let id = UUID()
        catalogID = id
        loadingCatalog = true
        catalogError = nil
        defer { if catalogID == id { loadingCatalog = false } }
        do {
            let found = try await catalog.discover(query: query)
            guard catalogID == id, !Task.isCancelled else { return }
            tracks = found
        } catch {
            guard catalogID == id, !Task.isCancelled else { return }
            tracks = []
            catalogError = (error as? CatalogError ?? .unavailable).localizedDescription
        }
    }

    func play(_ track: CatalogTrack) {
        play(track, in: [])
    }

    func play(_ track: CatalogTrack, in playlist: [CatalogTrack]) {
        queue.select(track)
        let related = playlist.contains(where: { $0.id == track.id }) ? MusicTaste.rank(playlist, seed: track) : []
        queue.append(related, seed: track)
        playlistIDs = Set(queue.upcoming.map(\.id))
        seed = track
        resetRadio()
        start(track)
        refillRadio()
    }

    func setRadioEnabled(_ enabled: Bool) {
        let wasWaitingToAdvance = advanceAfterRadio
        radioEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "songRadioEnabled")
        resetRadio()
        if enabled {
            seed = queue.current
            refillRadio()
        } else {
            queue.removeUpcoming(except: playlistIDs)
            if wasWaitingToAdvance { finishTrack() }
        }
        publishNowPlaying()
    }

    func retryRadio() {
        refillRadio()
    }

    func musicStyles() async throws -> [MusicStyle] {
        try await catalog.musicStyles()
    }

    func styleTracks(_ style: MusicStyle) async throws -> [CatalogTrack] {
        try await catalog.discover(style: style)
    }

    func tasteAdditions(to heard: [CatalogTrack]) async throws -> [CatalogTrack] {
        guard let seed = heard.first else { return [] }
        let candidates: [CatalogTrack]
        if let title = seed.musicStyle, let id = seed.musicStyleID {
            candidates = try await catalog.discover(style: MusicStyle(title: title, id: id))
        } else {
            candidates = try await catalog.related(seed: seed, continuation: nil).tracks
        }
        let known = Set(heard.map(\.id))
        return Array(MusicTaste.rank(candidates.filter { !known.contains($0.id) }, seed: seed).prefix(20))
    }

    private func recordListening(at position: Double) {
        guard player.timeControlStatus == .playing, position.isFinite,
              let track = queue.current, !recordedListening else {
            listeningPosition = nil
            return
        }
        defer { listeningPosition = position }
        guard let previous = listeningPosition else { return }
        let progress = position - previous
        if (0...2.5).contains(progress) { listeningSeconds += progress }
        let duration = player.currentItem?.duration.seconds ?? 0
        let threshold = duration.isFinite && duration > 0 ? min(20, max(2, duration / 2)) : 20
        guard listeningSeconds >= threshold else { return }
        recordedListening = true
        let prior = listeningHistory.first { $0.track.id == track.id }
        var remembered = track
        if track.musicStyle == nil {
            remembered.musicStyle = prior?.track.musicStyle
            remembered.musicStyleID = prior?.track.musicStyleID
        }
        listeningHistory.removeAll { $0.track.id == track.id }
        listeningHistory.insert(ListeningEntry(track: remembered, plays: min(prior?.plays ?? 0, 999_999) + 1), at: 0)
        if listeningHistory.count > 200 { listeningHistory.removeLast() }
        listeningMixes = MusicTaste.mixes(listeningHistory)
        if let data = try? JSONEncoder().encode(listeningHistory) {
            UserDefaults.standard.set(data, forKey: "listeningHistory")
        }
    }

    func setHallEnabled(_ enabled: Bool) {
        guard hallEnabled != enabled else { return }
        hallEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "concertHallEnabled")
        updateHall()
    }

    func toggle() { wantsPlayback ? pause() : resume() }

    func pause() {
        resumeAfterInterruption = false
        wantsPlayback = false
        advanceAfterRadio = false
        player.pause()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        publishNowPlaying()
    }

    func resume() {
        guard let track = queue.current else { return }
        if player.currentItem == nil && !loadingTrack {
            start(track)
        } else {
            wantsPlayback = true
            if player.currentItem != nil { playCurrentItem() }
            publishNowPlaying()
        }
    }

    func next() {
        if let track = queue.advance() {
            advanceAfterRadio = false
            start(track)
            refillRadio()
        } else if canGoNext {
            advanceAfterRadio = true
            refillRadio()
        }
    }

    func previous() {
        guard let track = queue.rewind() else { return }
        advanceAfterRadio = false
        start(track)
    }

    private func start(_ track: CatalogTrack) {
        loadTask?.cancel()
        clearItem()
        listeningPosition = nil
        listeningSeconds = 0
        recordedListening = false
        let id = UUID()
        loadID = id
        resumeAfterInterruption = false
        playbackError = nil
        loadingTrack = true
        wantsPlayback = true
        publishNowPlaying()
        let catalog = self.catalog

        loadTask = Task { [weak self] in
            do {
                let url = try await catalog.stream(for: track)
                guard let self, self.loadID == id, !Task.isCancelled else { return }
                let item = AVPlayerItem(url: url)
                self.observe(item, loadID: id)
                self.player.replaceCurrentItem(with: item)
                if self.wantsPlayback { self.playCurrentItem() }
                self.updateHall()
            } catch {
                guard let self, self.loadID == id, !Task.isCancelled else { return }
                self.failPlayback()
            }
        }
    }

    private func observe(_ item: AVPlayerItem, loadID: UUID) {
        itemStatus = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let status = item.status
            Task { @MainActor [weak self] in
                guard let self, self.loadID == loadID else { return }
                switch status {
                case .readyToPlay:
                    self.loadingTrack = false
                    self.publishNowPlaying()
                case .failed: self.failPlayback()
                default: break
                }
            }
        }
        for name in [AVPlayerItem.didPlayToEndTimeNotification, AVPlayerItem.failedToPlayToEndTimeNotification] {
            let observer = NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self] note in
                let ended = note.name == AVPlayerItem.didPlayToEndTimeNotification
                Task { @MainActor [weak self] in
                    guard let self, self.loadID == loadID else { return }
                    if ended { self.finishTrack() } else { self.failPlayback() }
                }
            }
            itemObservers.append(observer)
        }
    }

    private func playCurrentItem() {
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback)
            try audio.setActive(true)
            player.play()
        } catch {
            failPlayback()
        }
    }

    private func finishTrack() {
        guard wantsPlayback else { return }
        if canGoNext {
            next()
        } else {
            pauseAndRewind()
        }
    }

    private func pauseAndRewind() {
        pause()
        player.seek(to: .zero)
    }

    private func failPlayback() {
        clearItem()
        pause()
        loadingTrack = false
        playbackError = CatalogError.cannotPlay.localizedDescription
    }

    private func clearItem() {
        hallTask?.cancel()
        hallTask = nil
        hallUnavailable = false
        itemStatus = nil
        itemObservers.forEach { NotificationCenter.default.removeObserver($0) }
        itemObservers.removeAll()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func updateHall() {
        hallTask?.cancel()
        hallTask = nil
        hallUnavailable = false
        guard let item = player.currentItem else { return }
        guard hallEnabled else {
            item.audioMix = nil
            return
        }
        let asset = item.asset
        hallTask = Task { [weak self, weak item] in
            let track = try? await asset.loadTracks(withMediaType: .audio).first
            guard let self, let item, self.player.currentItem === item, !Task.isCancelled else { return }
            let mix = track.flatMap(HallAudioMix.make(track:))
            item.audioMix = mix
            self.hallUnavailable = mix == nil
            self.hallTask = nil
        }
    }

    private func resetRadio() {
        radioTask?.cancel()
        radioTask = nil
        radioID = UUID()
        radioContinuation = nil
        radioExhausted = false
        advanceAfterRadio = false
        loadingRadio = false
        radioError = nil
    }

    private func refillRadio() {
        guard radioTask == nil, radioEnabled, !radioExhausted,
              queue.upcoming.count < 4, let seed else { return }
        loadingRadio = true
        radioError = nil
        let id = radioID
        let initialContinuation = radioContinuation
        let known = Set((queue.history + queue.upcoming + [seed, queue.current ?? seed]).map(\.id))
        let catalog = self.catalog
        radioTask = Task { [weak self] in
            do {
                var continuation = initialContinuation
                var candidates: [CatalogTrack] = []
                for _ in 0..<3 {
                    let page = try await catalog.related(seed: seed, continuation: continuation)
                    let next = page.continuation == continuation ? nil : page.continuation
                    continuation = next
                    candidates = MusicTaste.rank(page.tracks.filter { !known.contains($0.id) }, seed: seed)
                    if !candidates.isEmpty || next == nil { break }
                }
                guard let self, self.radioID == id, !Task.isCancelled else { return }
                self.radioTask = nil
                self.loadingRadio = false
                self.radioContinuation = continuation
                self.radioExhausted = continuation == nil
                let queuedBefore = self.queue.upcoming.count
                self.queue.append(candidates, seed: seed)
                if self.queue.upcoming.count == queuedBefore { self.radioExhausted = true }
                if self.advanceAfterRadio {
                    self.advanceAfterRadio = false
                    if self.queue.upcoming.isEmpty {
                        self.pauseAndRewind()
                    } else {
                        self.next()
                    }
                }
                self.publishNowPlaying()
            } catch {
                guard let self, self.radioID == id, !Task.isCancelled else { return }
                self.radioTask = nil
                self.loadingRadio = false
                self.radioError = (error as? CatalogError ?? .unavailable).localizedDescription
                if self.advanceAfterRadio {
                    self.pauseAndRewind()
                }
            }
        }
    }

    private func handleInterruption(type: UInt?, flags: UInt) {
        if type == AVAudioSession.InterruptionType.began.rawValue {
            let wasPlaying = wantsPlayback
            pause()
            resumeAfterInterruption = wasPlaying
        } else if type == AVAudioSession.InterruptionType.ended.rawValue {
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: flags).contains(.shouldResume)
            if resumeAfterInterruption && shouldResume { resume() }
            resumeAfterInterruption = false
        }
    }

    private func addCommand(
        _ command: MPRemoteCommand, action: @escaping @MainActor (PlaybackModel) -> Void
    ) -> (MPRemoteCommand, Any) {
        let token = command.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                if let self { action(self) }
            }
            return .success
        }
        return (command, token)
    }

    private func publishNowPlaying() {
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.isEnabled = queue.current != nil
        commands.pauseCommand.isEnabled = queue.current != nil
        commands.togglePlayPauseCommand.isEnabled = queue.current != nil
        commands.nextTrackCommand.isEnabled = canGoNext
        commands.previousTrackCommand.isEnabled = !queue.history.isEmpty
        guard let track = queue.current else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        let elapsed = player.currentTime().seconds
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed.isFinite ? max(0, elapsed) : 0,
            MPNowPlayingInfoPropertyPlaybackRate: wantsPlayback ? 1 : 0
        ]
        if let duration = player.currentItem?.duration.seconds, duration.isFinite, duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        } else if let duration = track.duration {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
