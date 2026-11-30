//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

// swiftlint:disable hard_coded_display_string

import SwiftUI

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

    case artists
    case collections
    case playlists
    case favorites
    case songs

    var id: String { rawValue }

    var title: String {
        switch self {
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
    private var tab: MyTubeMusicTab = .artists

    @State
    private var searchText = ""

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
        HStack(alignment: .center, spacing: 20) {
            Text("Music")
                .font(.title2)
                .fontWeight(.bold)

            HStack(spacing: 12) {
                ForEach(MyTubeMusicTab.allCases) { item in
                    let isSelected = !isSearching && item == tab

                    Button {
                        searchText = ""
                        tab = item
                    } label: {
                        Text(item.title)
                            .font(.callout)
                            .fontWeight(isSelected ? .bold : .regular)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isSelected ? Color.red : Color(white: 0.25))
                }
            }

            Spacer()

            MyTubeSearchButton(text: $searchText, prompt: "Search songs")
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
        defer { isLoading = false }

        do {
            if isSearching {
                searchResults = try await MyTubeClient.shared.getMusicTracks(query: query)
            } else {
                switch tab {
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
                            .font(.largeTitle.bold())
                            .lineLimit(2)

                        Text("\(tracks.isEmpty ? source.trackCount : tracks.count) songs")
                            .font(.callout)
                            .foregroundStyle(.secondary)

                        MyTubeMusicPlayButtons(tracks: tracks)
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
        LazyVGrid(columns: columns, spacing: 14) {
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
            HStack(spacing: 16) {
                MyTubeArtworkView(imagePath: track.imageUrl, placeholderSystemName: "music.note")
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.callout)
                        .fontWeight(.semibold)
                        .lineLimit(1)

                    if let artist = track.artist {
                        Text(artist)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if player.currentTrack?.id == track.id {
                    Image(systemName: player.isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                        .foregroundStyle(.red)
                } else if let duration = durationText(track.duration) {
                    Text(duration)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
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
                    .font(.callout)
                    .fontWeight(.semibold)
                    .lineLimit(1)

                if let playerError = player.errorMessage {
                    Text(playerError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if let artist = track.artist {
                    Text(artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            Button {
                player.previous()
            } label: {
                Image(systemName: "backward.fill")
            }

            Button {
                player.togglePlayback()
            } label: {
                Image(systemName: playPauseSymbol)
            }

            Button {
                player.next()
            } label: {
                Image(systemName: "forward.fill")
            }

            Button {
                player.stop()
            } label: {
                Image(systemName: "xmark")
            }
        }
        .padding(.horizontal, 50)
        .padding(.vertical, 14)
        .background(.regularMaterial)
    }

    /// After a failed track, the play button retries that track.
    private var playPauseSymbol: String {
        if player.errorMessage != nil { return "arrow.clockwise" }
        return player.isPlaying ? "pause.fill" : "play.fill"
    }
}

private extension View {

    func myTubeMiniPlayer() -> some View {
        modifier(MyTubeMiniPlayerModifier())
    }
}
