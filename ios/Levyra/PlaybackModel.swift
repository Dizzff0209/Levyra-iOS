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
    @Published private(set) var catalogError: String?
    @Published private(set) var playbackError: String?
    @Published private(set) var radioError: String?

    private let catalog = AudiusCatalog()
    private let player = AVPlayer()
    private var loadTask: Task<Void, Never>?
    private var radioTask: Task<Void, Never>?
    private var loadID = UUID()
    private var radioID = UUID()
    private var catalogID = UUID()
    private var seed: CatalogTrack?
    private var radioOffset = 0
    private var radioExhausted = false
    private var advanceAfterRadio = false
    private var itemObservers: [NSObjectProtocol] = []
    private var itemStatus: NSKeyValueObservation?
    private var interruptionObserver: NSObjectProtocol?
    private var resumeAfterInterruption = false
    private var remoteCommands: [(MPRemoteCommand, Any)] = []

    init() {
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
        loadTask?.cancel()
        radioTask?.cancel()
        itemObservers.forEach { NotificationCenter.default.removeObserver($0) }
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        for (command, token) in remoteCommands { command.removeTarget(token) }
    }

    var canGoNext: Bool {
        !queue.upcoming.isEmpty || (radioEnabled && !radioExhausted && seed?.genre?.isEmpty == false)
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
            var seen = Set<String>()
            tracks = found.filter { $0.isPlayable && seen.insert($0.id).inserted }
        } catch {
            guard catalogID == id, !Task.isCancelled else { return }
            tracks = []
            catalogError = (error as? CatalogError ?? .unavailable).localizedDescription
        }
    }

    func play(_ track: CatalogTrack) {
        queue.select(track)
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
            queue.removeUpcoming()
            if wasWaitingToAdvance { finishTrack() }
        }
        publishNowPlaying()
    }

    func retryRadio() {
        refillRadio()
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

    func playUpcoming(_ track: CatalogTrack) {
        guard let selected = queue.chooseUpcoming(id: track.id) else { return }
        advanceAfterRadio = false
        start(selected)
        refillRadio()
    }

    func previous() {
        guard let track = queue.rewind() else { return }
        advanceAfterRadio = false
        start(track)
    }

    private func start(_ track: CatalogTrack) {
        loadTask?.cancel()
        clearItem()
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
                case .readyToPlay: self.loadingTrack = false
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
        itemStatus = nil
        itemObservers.forEach { NotificationCenter.default.removeObserver($0) }
        itemObservers.removeAll()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func resetRadio() {
        radioTask?.cancel()
        radioTask = nil
        radioID = UUID()
        radioOffset = 0
        radioExhausted = false
        advanceAfterRadio = false
        loadingRadio = false
        radioError = nil
    }

    private func refillRadio() {
        guard radioTask == nil, radioEnabled, !radioExhausted,
              queue.upcoming.count < 4, let seed, let genre = seed.genre, !genre.isEmpty else { return }
        loadingRadio = true
        radioError = nil
        let id = radioID
        let offset = radioOffset
        let catalog = self.catalog
        radioTask = Task { [weak self] in
            do {
                let candidates = try await catalog.related(genre: genre, offset: offset)
                guard let self, self.radioID == id, !Task.isCancelled else { return }
                self.radioTask = nil
                self.loadingRadio = false
                self.radioOffset += candidates.count
                self.radioExhausted = candidates.count < RadioQueue.limit
                let queuedBefore = self.queue.upcoming.count
                self.queue.append(candidates, matching: seed)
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
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyPlaybackDuration: track.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed.isFinite ? max(0, elapsed) : 0,
            MPNowPlayingInfoPropertyPlaybackRate: wantsPlayback ? 1 : 0
        ]
    }
}
