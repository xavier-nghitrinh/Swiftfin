//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

// swiftlint:disable hard_coded_display_string

import SwiftUI
import UIKit

// MARK: - Source

/// A group of songs that can be opened and played as a whole.
enum MyTubeMusicSource: Hashable {

    case artist(MyTubeMusicGroup)
    case collection(MyTubeMusicGroup)
    case playlist(MyTubeMusicPlaylist)

    var routeId: String {
        switch self {
        case let .artist(group): return "myTubeMusicArtist-\(group.name)"
        case let .collection(group): return "myTubeMusicCollection-\(group.name)"
        case let .playlist(playlist): return "myTubeMusicPlaylist-\(playlist.id)"
        }
    }

    var title: String {
        switch self {
        case let .artist(group), let .collection(group): return group.name
        case let .playlist(playlist): return playlist.name
        }
    }

    var trackCount: Int {
        switch self {
        case let .artist(group), let .collection(group): return group.trackCount
        case let .playlist(playlist): return playlist.trackCount
        }
    }

    var imageUrl: String? {
        switch self {
        case let .artist(group), let .collection(group): return group.imageUrl
        case let .playlist(playlist): return playlist.imageUrl
        }
    }

    var placeholderSystemName: String {
        switch self {
        case .artist: return "person.wave.2"
        case .collection: return "square.stack"
        case .playlist: return "music.note.list"
        }
    }

    @MainActor
    func loadTracks() async throws -> [MyTubeMusicTrack] {
        switch self {
        case let .artist(group):
            return try await MyTubeClient.shared.getMusicArtistTracks(artist: group.name)
        case let .collection(group):
            return try await MyTubeClient.shared.getMusicCollectionTracks(collection: group.name)
        case let .playlist(playlist):
            return try await MyTubeClient.shared.getMusicPlaylist(playlistId: playlist.id).tracks ?? []
        }
    }
}

private enum MyTubeMusicTab: String, CaseIterable, Identifiable {

    case recent
    case artists
    case collections
    case playlists
    case favorites
    case songs

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recent: return "Recently Played"
        case .artists: return "Artists"
        case .collections: return "Collections"
        case .playlists: return "Playlists"
        case .favorites: return "Favorites"
        case .songs: return "All Songs"
        }
    }
}

// MARK: - Browse

struct MyTubeMusicView: View {

    @Router
    private var router

    @ObservedObject
    private var player = MyTubeMusicPlayer.shared

    @State
    private var tab: MyTubeMusicTab = .recent

    @State
    private var searchText = ""

    @State
    private var recent: [MyTubeMusicTrack] = []

    @State
    private var artists: [MyTubeMusicGroup] = []

    @State
    private var collections: [MyTubeMusicGroup] = []

    @State
    private var playlists: [MyTubeMusicPlaylist] = []

    @State
    private var favorites: [MyTubeMusicTrack] = []

    @State
    private var songs: [MyTubeMusicTrack] = []

    @State
    private var searchResults: [MyTubeMusicTrack] = []

    @State
    private var isLoading = false

    @State
    private var errorMessage: String?

    private var query: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool {
        !query.isEmpty
    }

    /// Changing the tab or the search query reloads what is shown.
    private var loadKey: String {
        "\(tab.rawValue)|\(query)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                header

                if let errorMessage {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 50)
                }

                content
            }
            .padding(.bottom, 60)
        }
        .myTubeMiniPlayer()
        .task(id: loadKey) {
            await load()
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            ForEach(MyTubeMusicTab.allCases) { item in
                let isSelected = !isSearching && item == tab

                Button {
                    searchText = ""
                    tab = item
                } label: {
                    Text(item.title)
                        .font(.caption)
                        .fontWeight(isSelected ? .bold : .regular)
                        .lineLimit(1)
                }
                .buttonStyle(MyTubeCompactButtonStyle(isSelected: isSelected))
            }

            MyTubeMusicTransportButtons()

            Spacer(minLength: 0)

            MyTubeSearchButton(text: $searchText, prompt: "Search songs", iconOnly: true)
        }
        .padding(.horizontal, 50)
        .padding(.top, 20)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if isSearching {
            trackSection(title: "Results for \"\(query)\"", tracks: searchResults, emptyMessage: "No songs match your search.")
        } else {
            switch tab {
            case .recent:
                trackSection(
                    title: "Recently Played",
                    tracks: recent,
                    emptyMessage: "Nothing played yet. Songs you play will show up here."
                )
            case .artists:
                groupGrid(artists, emptyMessage: "No artists yet.") { .artist($0) }
            case .collections:
                groupGrid(collections, emptyMessage: "No collections yet.") { .collection($0) }
            case .playlists:
                playlistGrid
            case .favorites:
                trackSection(
                    title: "Favorites",
                    tracks: favorites,
                    emptyMessage: "No favorites yet. Favorite songs from the web app and they will show up here."
                )
            case .songs:
                trackSection(
                    title: "All Songs",
                    tracks: songs,
                    emptyMessage: "No music. Use Add to Music on a YouTube playlist to add it here."
                )
            }
        }
    }

    private func trackSection(title: String, tracks: [MyTubeMusicTrack], emptyMessage: String) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            if tracks.isEmpty {
                placeholder(emptyMessage)
            } else {
                HStack(spacing: 24) {
                    Text("\(title) • \(tracks.count) songs")
                        .font(.title3)
                        .fontWeight(.bold)

                    Spacer()

                    MyTubeMusicPlayButtons(tracks: tracks)
                }
                .padding(.horizontal, 50)

                MyTubeMusicTrackList(tracks: tracks)
                    .padding(.horizontal, 50)
            }
        }
    }

    @ViewBuilder
    private func groupGrid(
        _ groups: [MyTubeMusicGroup],
        emptyMessage: String,
        source: @escaping (MyTubeMusicGroup) -> MyTubeMusicSource
    ) -> some View {
        if groups.isEmpty {
            placeholder(emptyMessage)
        } else {
            LazyVGrid(columns: MyTubeMusicMetrics.gridColumns, alignment: .leading, spacing: 36) {
                ForEach(groups) { group in
                    sourceCard(source(group), subtitle: "\(group.trackCount) songs")
                }
            }
            .padding(.horizontal, 50)
            .focusEffectDisabled()
        }
    }

    @ViewBuilder
    private var playlistGrid: some View {
        if playlists.isEmpty {
            placeholder("No playlists yet. Create one from the web app.")
        } else {
            LazyVGrid(columns: MyTubeMusicMetrics.gridColumns, alignment: .leading, spacing: 36) {
                ForEach(playlists) { playlist in
                    sourceCard(.playlist(playlist), subtitle: "\(playlist.trackCount) songs")
                }
            }
            .padding(.horizontal, 50)
            .focusEffectDisabled()
        }
    }

    /// Select opens the song list. Press and hold plays it straight away.
    private func sourceCard(_ source: MyTubeMusicSource, subtitle: String) -> some View {
        var isArtist = false
        if case .artist = source { isArtist = true }

        return MyTubeMusicCard(
            imagePath: source.imageUrl,
            placeholderSystemName: source.placeholderSystemName,
            title: source.title,
            subtitle: subtitle,
            isCircular: isArtist
        ) {
            router.route(to: .myTubeMusicDetail(source: source))
        }
        .contextMenu {
            Button {
                play(source, shuffled: false)
            } label: {
                Label("Play", systemImage: "play.fill")
            }

            Button {
                play(source, shuffled: true)
            } label: {
                Label("Shuffle", systemImage: "shuffle")
            }
        }
    }

    @ViewBuilder
    private func placeholder(_ message: String) -> some View {
        if isLoading {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 120)
        } else {
            Text(message)
                .font(.title3)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 120)
        }
    }

    // MARK: Loading

    private func play(_ source: MyTubeMusicSource, shuffled: Bool) {
        Task {
            do {
                let tracks = try await source.loadTracks()
                player.play(tracks, shuffled: shuffled)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func load() async {
        isLoading = true
        defer {
            if !Task.isCancelled {
                isLoading = false
            }
        }

        do {
            if isSearching {
                searchResults = try await MyTubeClient.shared.getMusicTracks(query: query)
            } else {
                switch tab {
                case .recent: recent = try await MyTubeClient.shared.getMusicRecentlyPlayed()
                case .artists: artists = try await MyTubeClient.shared.getMusicArtists()
                case .collections: collections = try await MyTubeClient.shared.getMusicCollections()
                case .playlists: playlists = try await MyTubeClient.shared.getMusicPlaylists()
                case .favorites: favorites = try await MyTubeClient.shared.getMusicFavorites()
                case .songs: songs = try await MyTubeClient.shared.getMusicTracks()
                }
            }
            errorMessage = nil
        } catch {
            if !Task.isCancelled {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Detail

/// The songs of one artist, collection, or playlist, with Play and Shuffle on top.
struct MyTubeMusicDetailView: View {

    let source: MyTubeMusicSource

    @State
    private var tracks: [MyTubeMusicTrack] = []

    @State
    private var isLoading = true

    @State
    private var errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                HStack(spacing: 36) {
                    MyTubeArtworkView(imagePath: source.imageUrl, placeholderSystemName: source.placeholderSystemName)
                        .frame(width: 220, height: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                    VStack(alignment: .leading, spacing: 16) {
                        Text(source.title)
                            .font(.title2.bold())
                            .lineLimit(2)

                        Text("\(tracks.isEmpty ? source.trackCount : tracks.count) songs")
                            .font(.callout)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 16) {
                            MyTubeMusicPlayButtons(tracks: tracks)
                            MyTubeMusicTransportButtons()
                        }
                    }

                    Spacer()
                }
                .padding(.horizontal, 50)
                .padding(.top, 20)

                if let errorMessage {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 50)
                } else if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 80)
                } else if tracks.isEmpty {
                    Text("No songs.")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 80)
                } else {
                    MyTubeMusicTrackList(tracks: tracks)
                        .padding(.horizontal, 50)
                }
            }
            .padding(.bottom, 60)
        }
        .myTubeMiniPlayer()
        .task {
            do {
                tracks = try await source.loadTracks()
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }
}

// MARK: - Components

enum MyTubeMusicMetrics {

    static let cardWidth: CGFloat = 260
    static let spacing: CGFloat = 30
    static let columnCount = 6

    static var gridColumns: [GridItem] {
        Array(repeating: GridItem(.fixed(cardWidth), spacing: spacing), count: columnCount)
    }
}

private struct MyTubeMusicCard: View {

    let imagePath: String?
    let placeholderSystemName: String
    let title: String
    let subtitle: String
    let isCircular: Bool
    let action: () -> Void

    var body: some View {
        MyTubeTileButton(action: action) { isFocused in
            VStack(alignment: .leading, spacing: 10) {
                MyTubeArtworkView(imagePath: imagePath, placeholderSystemName: placeholderSystemName)
                    .frame(width: MyTubeMusicMetrics.cardWidth, height: MyTubeMusicMetrics.cardWidth)
                    .clipShape(RoundedRectangle(cornerRadius: isCircular ? MyTubeMusicMetrics.cardWidth / 2 : 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: isCircular ? MyTubeMusicMetrics.cardWidth / 2 : 12)
                            .stroke(isFocused ? Color.white : .clear, lineWidth: MyTubeTileMetrics.focusBorderWidth)
                            .allowsHitTesting(false)
                    }

                Text(title)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .lineLimit(2)
                    .multilineTextAlignment(isCircular ? .center : .leading)
                    .frame(width: MyTubeMusicMetrics.cardWidth, height: 56, alignment: isCircular ? .top : .topLeading)

                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: MyTubeMusicMetrics.cardWidth, alignment: isCircular ? .center : .leading)
            }
            .scaleEffect(isFocused ? 1.05 : 1.0)
            .animation(.easeOut(duration: 0.15), value: isFocused)
        }
    }
}

private struct MyTubeMusicPlayButtons: View {

    @ObservedObject
    private var player = MyTubeMusicPlayer.shared

    let tracks: [MyTubeMusicTrack]

    var body: some View {
        HStack(spacing: 16) {
            Button {
                player.play(tracks, shuffled: false)
            } label: {
                Label("Play", systemImage: "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)

            Button {
                player.play(tracks, shuffled: true)
            } label: {
                Label("Shuffle", systemImage: "shuffle")
            }
            .buttonStyle(.bordered)
        }
        .disabled(tracks.isEmpty)
    }
}

/// Compact two-column song list. Selecting a song plays it and carries on with the songs after it.
private struct MyTubeMusicTrackList: View {

    @ObservedObject
    private var player = MyTubeMusicPlayer.shared

    let tracks: [MyTubeMusicTrack]

    private let columns = [
        GridItem(.flexible(), spacing: 24),
        GridItem(.flexible(), spacing: 24)
    ]

    private func durationText(_ seconds: Double) -> String? {
        guard seconds > 0 else { return nil }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    var body: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            // Offset ids because a playlist can contain the same track more than once.
            ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                row(track, index: index)
            }
        }
        .focusEffectDisabled()
    }

    private func row(_ track: MyTubeMusicTrack, index: Int) -> some View {
        MyTubeTileButton(action: {
            player.play(at: index, in: tracks)
        }) { isFocused in
            HStack(spacing: 14) {
                MyTubeArtworkView(imagePath: track.imageUrl, placeholderSystemName: "music.note")
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                VStack(alignment: .leading, spacing: 1) {
                    MyTubeMarqueeText(text: track.title, font: .system(size: 22, weight: .semibold), isScrolling: isFocused)

                    if let artist = track.artist {
                        MyTubeMarqueeText(text: artist, font: .system(size: 18), isScrolling: isFocused)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 8)

                if player.currentTrack?.id == track.id {
                    Image(systemName: player.isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.red)
                } else if let duration = durationText(track.duration) {
                    Text(duration)
                        .font(.system(size: 18))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isFocused ? Color.white.opacity(0.24) : Color.white.opacity(0.07),
                in: RoundedRectangle(cornerRadius: 12)
            )
            .scaleEffect(isFocused ? 1.02 : 1.0)
            .animation(.easeOut(duration: 0.15), value: isFocused)
        }
    }
}

// MARK: - Now playing

/// A fixed bar at the bottom of the screen, outside the scrolling content, so it is never pushed out of view.
/// The remote's Play/Pause button also pauses and resumes music from any music screen.
private struct MyTubeMiniPlayerModifier: ViewModifier {

    @ObservedObject
    private var player = MyTubeMusicPlayer.shared

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let track = player.currentTrack {
                    bar(track)
                }
            }
            .onPlayPauseCommand {
                if player.currentTrack != nil {
                    player.togglePlayback()
                }
            }
    }

    private func bar(_ track: MyTubeMusicTrack) -> some View {
        HStack(spacing: 24) {
            MyTubeArtworkView(imagePath: track.imageUrl, placeholderSystemName: "music.note")
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 4) {
                Text(track.title)
                    .font(.footnote)
                    .fontWeight(.semibold)
                    .lineLimit(1)

                if let playerError = player.errorMessage {
                    Text(playerError)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if let artist = track.artist {
                    Text(artist)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: 420, alignment: .leading)

            MyTubeMusicProgressBar(clock: player.clock)
        }
        .padding(.horizontal, 50)
        .padding(.vertical, 14)
        .background(.regularMaterial)
    }
}

/// Elapsed time, a progress bar, and the track length.
private struct MyTubeMusicProgressBar: View {

    @ObservedObject
    var clock: MyTubeMusicClock

    private func text(_ seconds: Double) -> String {
        let total = Int(max(seconds, 0))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    var body: some View {
        HStack(spacing: 16) {
            Text(text(clock.time))
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(.secondary)

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.25))

                    Capsule()
                        .fill(Color.red)
                        .frame(width: geometry.size.width * clock.fraction)
                }
            }
            .frame(height: 8)

            Text(text(clock.duration))
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }
}

/// Previous, Play/Pause, Next, and Lyrics for the header of a music screen. Nothing shows until a song is playing.
private struct MyTubeMusicTransportButtons: View {

    @ObservedObject
    private var player = MyTubeMusicPlayer.shared

    /// After a failed track, the play button retries that track.
    private var playPauseSymbol: String {
        if player.errorMessage != nil { return "arrow.clockwise" }
        return player.isPlaying ? "pause.fill" : "play.fill"
    }

    var body: some View {
        if player.currentTrack != nil {
            HStack(spacing: 10) {
                iconButton("backward.fill") {
                    player.previous()
                }

                iconButton(playPauseSymbol) {
                    player.togglePlayback()
                }

                iconButton("forward.fill") {
                    player.next()
                }

                iconButton("textformat") {
                    player.isNowPlayingVisible = true
                }
            }
            .padding(.leading, 14)
        }
    }

    private func iconButton(_ systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.caption)
        }
        .buttonStyle(MyTubeCompactButtonStyle())
    }
}

private enum MyTubeNowPlayingFocus: Hashable {

    case generateLyrics
}

/// The full-screen now-playing screen: blank top, scrolling lyrics, and a dancing waveform tinted from the song's thumbnail.
/// It is presented above the whole tab view, so it has no tab bar. Menu closes it.
private struct MyTubeNowPlayingScreen: View {

    @ObservedObject
    private var player = MyTubeMusicPlayer.shared

    @StateObject
    private var palette = MyTubeThumbnailPalette()

    @FocusState
    private var focusedControl: MyTubeNowPlayingFocus?

    var body: some View {
        GeometryReader { geometry in
            let unit = geometry.size.height / 9

            VStack(spacing: 0) {
                Color.clear
                    .frame(height: unit)

                MyTubeLyricsPane(focus: $focusedControl)
                    .frame(maxWidth: 1200)
                    .frame(height: unit * 5)

                MyTubeWaveformView(colors: palette.colors, isPlaying: player.isPlaying)
                    .frame(maxWidth: 1400)
                    .frame(height: unit * 3)
                    .padding(.horizontal, 60)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background {
            ZStack {
                Color.black

                LinearGradient(
                    colors: [.clear, palette.colors[0].opacity(0.3)],
                    startPoint: .center,
                    endPoint: .bottom
                )
            }
            .ignoresSafeArea()
        }
        // Keeps a focusable view so Menu is handled here rather than by the navigation stack or tab bar.
        // Focus goes to the AI button when it is on screen, so the remote can reach it.
        .focusable()
        .focusEffectDisabled()
        .defaultFocus($focusedControl, .generateLyrics)
        .onAppear {
            // Stops tvOS starting the screensaver while lyrics and the waveform are on screen.
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onExitCommand {
            player.isNowPlayingVisible = false
        }
        .onPlayPauseCommand {
            player.togglePlayback()
        }
        .task(id: player.currentTrack?.id) {
            await palette.load(imagePath: player.currentTrack?.imageUrl)
        }
    }
}

/// Shows the now-playing screen as a full-screen cover above the tab view, the same way the YouTube player is shown.
private struct MyTubeNowPlayingCoverModifier: ViewModifier {

    @ObservedObject
    private var player = MyTubeMusicPlayer.shared

    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: Binding(
                get: { player.isNowPlayingVisible && player.currentTrack != nil },
                set: { player.isNowPlayingVisible = $0 }
            )) {
                MyTubeNowPlayingScreen()
            }
    }
}

/// Lyrics for the current song. The server checks saved lyrics and LRCLIB; when neither has them,
/// the user can generate them with AI.
private struct MyTubeLyricsPane: View {

    private enum Status {

        case loading
        case ready(MyTubeLyrics)
        /// Carries the lookup error, if the lookup failed rather than finding nothing.
        case missing(String?)
        case generating
    }

    var focus: FocusState<MyTubeNowPlayingFocus?>.Binding

    @ObservedObject
    private var player = MyTubeMusicPlayer.shared

    @State
    private var status: Status = .loading

    var body: some View {
        Group {
            switch status {
            case .loading, .ready(.instrumental):
                Color.clear
            case let .ready(.synced(lines)):
                MyTubeSyncedLyrics(lines: lines, clock: player.clock)
            case let .ready(.plain(text)):
                ScrollView {
                    // Each paragraph can take focus, which lets the remote scroll the text.
                    VStack(spacing: 28) {
                        ForEach(Array(paragraphs(text).enumerated()), id: \.offset) { _, paragraph in
                            Text(paragraph)
                                .font(.system(size: 30))
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                                .focusable()
                        }
                    }
                    .padding(.vertical, 40)
                }
            case let .missing(error):
                missingContent(error)
            case .generating:
                VStack(spacing: 20) {
                    ProgressView()

                    Text("Generating lyrics with AI")
                        .font(.system(size: 30))

                    Text("This can take a few minutes.")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: player.currentTrack?.id) {
            status = .loading
            guard let track = player.currentTrack else { return }

            do {
                let lyrics = try await MyTubeClient.shared.getMusicLyrics(trackId: track.id)
                guard !Task.isCancelled else { return }

                if let lyrics {
                    status = .ready(lyrics)
                } else {
                    status = .missing(nil)
                }
            } catch {
                guard !Task.isCancelled else { return }
                status = .missing(error.localizedDescription)
            }
        }
    }

    @ViewBuilder
    private func missingContent(_ error: String?) -> some View {
        VStack(spacing: 28) {
            Text("No lyrics found")
                .font(.system(size: 30))
                .foregroundStyle(.secondary)

            if let error {
                Text(error)
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button {
                guard let track = player.currentTrack else { return }
                Task { await generate(for: track) }
            } label: {
                Text("Generate lyrics with AI")
            }
            .buttonStyle(MyTubeCompactButtonStyle())
            .focused(focus, equals: .generateLyrics)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Runs to completion even if the song changes, since the server saves the result for later.
    /// Only the song still playing gets the result on screen.
    private func generate(for track: MyTubeMusicTrack) async {
        status = .generating

        do {
            let lyrics = try await MyTubeClient.shared.generateMusicLyrics(trackId: track.id)
            guard player.currentTrack?.id == track.id else { return }
            status = .ready(lyrics)
        } catch {
            guard player.currentTrack?.id == track.id else { return }
            status = .missing(error.localizedDescription)
        }
    }

    private func paragraphs(_ text: String) -> [String] {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

/// Lines that scroll by themselves, keeping the one being sung in the middle and highlighted.
private struct MyTubeSyncedLyrics: View {

    let lines: [MyTubeLyricLine]

    @ObservedObject
    var clock: MyTubeMusicClock

    private var activeIndex: Int? {
        lines.lastIndex { $0.time <= clock.time }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 24) {
                    ForEach(lines) { line in
                        Text(line.text.isEmpty ? " " : line.text)
                            .font(.system(size: line.id == activeIndex ? 40 : 30, weight: line.id == activeIndex ? .bold : .regular))
                            .foregroundStyle(line.id == activeIndex ? Color.white : Color.white.opacity(0.4))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .id(line.id)
                    }
                }
                .padding(.vertical, 180)
                .animation(.easeInOut(duration: 0.25), value: activeIndex)
            }
            .onChange(of: activeIndex, initial: true) { _, index in
                guard let index else { return }
                withAnimation(.easeInOut(duration: 0.5)) {
                    proxy.scrollTo(index, anchor: .center)
                }
            }
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.2),
                        .init(color: .black, location: 0.8),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }
}

/// Mirrored bars that move while music plays. They are an animation, not a live analysis of the audio,
/// because the streamed audio can't be sampled.
private struct MyTubeWaveformView: View {

    let colors: [Color]
    let isPlaying: Bool

    private let barCount = 56

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isPlaying)) { context in
            let time = context.date.timeIntervalSinceReferenceDate

            GeometryReader { geometry in
                HStack(alignment: .center, spacing: 8) {
                    ForEach(0 ..< barCount, id: \.self) { index in
                        Capsule()
                            .fill(LinearGradient(colors: colors, startPoint: .bottom, endPoint: .top))
                            .frame(height: max(10, geometry.size.height * level(index, time: time)))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func level(_ index: Int, time: Double) -> CGFloat {
        guard isPlaying else { return 0.06 }

        let x = Double(index)
        let wave = sin(time * 3.1 + x * 0.55) * 0.4 + sin(time * 5.3 + x * 1.37) * 0.35 + sin(time * 1.7 + x * 0.21) * 0.25
        let energy = (wave + 1) / 2
        // Bars toward the middle swing wider than those at the edges.
        let taper = 0.35 + 0.65 * sin(Double.pi * (x + 0.5) / Double(barCount))
        return CGFloat(0.1 + 0.9 * energy * taper)
    }
}

// MARK: - Marquee

private struct MyTubeTextWidthKey: PreferenceKey {

    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct MyTubeContainerWidthKey: PreferenceKey {

    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// One line of text that ends in "…" when it doesn't fit, and scrolls back and forth to show all of it while `isScrolling`.
private struct MyTubeMarqueeText: View {

    let text: String
    let font: Font
    let isScrolling: Bool

    @State
    private var textWidth: CGFloat = 0

    @State
    private var containerWidth: CGFloat = 0

    private var overflow: CGFloat {
        max(textWidth - containerWidth, 0)
    }

    var body: some View {
        Text(text)
            .font(font)
            .lineLimit(1)
            .opacity(isScrolling && overflow > 1 ? 0 : 1)
            .background(
                GeometryReader { geometry in
                    Color.clear.preference(key: MyTubeContainerWidthKey.self, value: geometry.size.width)
                }
            )
            .background(
                Text(text)
                    .font(font)
                    .fixedSize()
                    .opacity(0)
                    .background(
                        GeometryReader { geometry in
                            Color.clear.preference(key: MyTubeTextWidthKey.self, value: geometry.size.width)
                        }
                    )
            )
            .onPreferenceChange(MyTubeContainerWidthKey.self) { containerWidth = $0 }
            .onPreferenceChange(MyTubeTextWidthKey.self) { textWidth = $0 }
            .overlay(alignment: .leading) {
                if isScrolling, overflow > 1 {
                    MyTubeMarqueeScroller(text: text, font: font, distance: overflow + 12)
                }
            }
            .clipped()
    }
}

private struct MyTubeMarqueeScroller: View {

    let text: String
    let font: Font
    let distance: CGFloat

    @State
    private var offset: CGFloat = 0

    var body: some View {
        Text(text)
            .font(font)
            .fixedSize()
            .offset(x: offset)
            .onAppear {
                withAnimation(.linear(duration: Double(distance) / 40).delay(0.8).repeatForever(autoreverses: true)) {
                    offset = -distance
                }
            }
    }
}

private extension View {

    func myTubeMiniPlayer() -> some View {
        modifier(MyTubeMiniPlayerModifier())
    }
}

extension View {

    /// Attach once at the root of the app's tab view, so the now-playing screen covers the tabs.
    func myTubeNowPlayingCover() -> some View {
        modifier(MyTubeNowPlayingCoverModifier())
    }
}
