import SwiftUI
import UIKit

@main
@MainActor
struct LevyraApp: App {
    @StateObject private var model = PlaybackModel()

    var body: some Scene {
        WindowGroup {
            MusicLibrary(model: model)
                .tint(Color(red: 0.30, green: 0.43, blue: 0.96))
        }
    }
}

private struct MusicLibrary: View {
    @ObservedObject var model: PlaybackModel
    @State private var query = ""
    @State private var submittedQuery = ""
    @State private var reloadID = UUID()

    var body: some View {
        TabView {
            NavigationStack {
                List {
                    if model.loadingCatalog {
                        ProgressView("Loading music")
                    } else if let error = model.catalogError {
                        InlineStatus(message: error, retry: { reloadID = UUID() })
                    } else if model.tracks.isEmpty {
                        Text("No tracks found").foregroundStyle(.secondary)
                    } else {
                        Section(LocalizedStringKey(submittedQuery.isEmpty ? "Trending on Audius" : "Search results")) {
                            ForEach(model.tracks) { track in
                                Button { model.play(track) } label: { TrackRow(track: track) }
                                    .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .navigationTitle("Levyra")
                .searchable(text: $query, prompt: "Search Audius for songs and artists")
                .onSubmit(of: .search, submit)
                .onChange(of: query) { if $0.isEmpty && !submittedQuery.isEmpty { submit() } }
                .task(id: reloadID) { await model.search(submittedQuery) }
                .safeAreaInset(edge: .bottom, spacing: 0) { playbackBar }
            }
            .tabItem { Label("Music", systemImage: "music.note") }

            NavigationStack {
                List {
                    Toggle("Song Radio", isOn: Binding(get: { model.radioEnabled }, set: model.setRadioEnabled))
                    if let track = model.queue.current {
                        Section("Now playing") { TrackRow(track: track) }
                    }
                    Section("Up next") {
                        ForEach(model.queue.upcoming) { track in
                            Button { model.playUpcoming(track) } label: { TrackRow(track: track) }
                                .buttonStyle(.plain)
                        }
                        if model.loadingRadio {
                            ProgressView("Finding similar tracks")
                        } else if let error = model.radioError {
                            InlineStatus(message: error, retry: model.retryRadio)
                        } else if model.queue.upcoming.isEmpty {
                            Text("No upcoming tracks").foregroundStyle(.secondary)
                        }
                    }
                }
                .navigationTitle("Queue")
                .safeAreaInset(edge: .bottom, spacing: 0) { playbackBar }
            }
            .tabItem { Label("Queue", systemImage: "list.bullet") }
        }
    }

    private func submit() {
        submittedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        reloadID = UUID()
    }

    @ViewBuilder
    private var playbackBar: some View {
        if let track = model.queue.current {
            VStack(alignment: .leading, spacing: 7) {
                if let error = model.playbackError {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    TrackArtwork(track: track, size: 40)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 2)
                    if model.loadingTrack {
                        ProgressView().controlSize(.small).accessibilityLabel("Loading track")
                    }
                    Button(action: model.previous) { Image(systemName: "backward.end.fill") }
                        .accessibilityLabel("Previous")
                        .disabled(model.queue.history.isEmpty)
                    Button(action: model.toggle) {
                        Image(systemName: model.wantsPlayback ? "pause.fill" : "play.fill")
                    }
                    .accessibilityLabel(Text(model.wantsPlayback ? "Pause" : "Play"))
                    Button(action: model.next) { Image(systemName: "forward.end.fill") }
                        .accessibilityLabel("Next")
                        .disabled(!model.canGoNext)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial)
            .overlay(alignment: .top) { Divider() }
        }
    }
}

private struct TrackRow: View {
    let track: CatalogTrack

    var body: some View {
        HStack(spacing: 12) {
            TrackArtwork(track: track, size: 48)
            VStack(alignment: .leading, spacing: 4) {
                Text(track.title).font(.body.weight(.semibold)).lineLimit(2)
                Text([track.artist, track.genre].compactMap { $0 }.joined(separator: " · "))
                    .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text(Duration.seconds(Int64(track.duration)).formatted(.time(pattern: .minuteSecond)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct InlineStatus: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(message).foregroundStyle(.secondary)
            Button("Retry", action: retry)
        }
    }
}

private struct TrackArtwork: View {
    let track: CatalogTrack
    let size: CGFloat
    @State private var artwork: UIImage?
    private static let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    var body: some View {
        ZStack {
            Color.accentColor.opacity(0.13)
            if let artwork {
                Image(uiImage: artwork).resizable().scaledToFill()
            } else {
                Image(systemName: "music.note").foregroundStyle(Color.accentColor)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .accessibilityHidden(true)
        .task(id: track.artworkURL) {
            artwork = nil
            guard let url = track.artworkURL else { return }
            if let cached = Self.cache.object(forKey: url as NSURL) {
                artwork = cached
            } else if let data = try? await AudiusCatalog().artwork(at: url), !Task.isCancelled,
                      let image = UIImage(data: data), image.size.width <= 2048, image.size.height <= 2048 {
                artwork = image
                Self.cache.setObject(image, forKey: url as NSURL,
                                     cost: Int(image.size.width * image.size.height * 4))
            }
        }
    }
}
