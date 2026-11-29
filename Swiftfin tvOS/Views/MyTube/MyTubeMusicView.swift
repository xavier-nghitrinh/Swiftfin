//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

private enum MyTubeMusicTab: String, CaseIterable, Identifiable {

    case songs
    case artists
    case collections
    case favorites
    case playlists

    var id: String { rawValue }

    var title: String {
        switch self {
        case .songs: return "Songs"
        case .artists: return "Artists"
        case .collections: return "Collections"
        case .favorites: return "Favorites"
        case .playlists: return "Playlists"
        }
    }
}

struct MyTubeMusicView: View {

    @ObservedObject
    private var player = MyTubeMusicPlayer.shared

    @State
    private var tab: MyTubeMusicTab = .songs

    @State
    private var searchText = ""

    @State
    private var tracks: [MyTubeMusicTrack] = []

    @State
    private var groups: [MyTubeMusicGroup] = []

    @State
    private var playlists: [MyTubeMusicPlaylist] = []

    @State
    private var selectedGroup: MyTubeMusicGroup?

    @State
    private var selectedPlaylist: MyTubeMusicPlaylist?

    @State
    private var isLoading = false

    @State
    private var errorMessage: String?

    /// Changing any of these reloads the visible list.
    private var loadKey: String {
        let query = tab == .songs ? searchText : ""
        return [tab.rawValue, selectedGroup?.id ?? "", selectedPlaylist?.id ?? "", query].joined(separator: "|")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            tabBar

            if let track = player.currentTrack {
                nowPlayingBar(track)
            }

            if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.secondary)
            }

            content
        }
        .padding(.horizontal, 48)
        .searchable(text: $searchText, prompt: "Search songs")
        .task(id: loadKey) {
            await loadCurrent()
        }
        .task {
            await loadPlaylists()
        }
        .onChange(of: tab) { _, _ in
            selectedGroup = nil
            selectedPlaylist = nil
            tracks = []
            groups = []
        }
    }

    // MARK: - Tabs

    private var tabBar: some View {
        HStack(spacing: 16) {
            ForEach(MyTubeMusicTab.allCases) { item in
                Button {
                    tab = item
                } label: {
                    Text(item.title)
                        .font(.headline)
                        .foregroundStyle(item == tab ? Color.primary : Color.secondary)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                        .background(item == tab ? Color.white.opacity(0.2) : Color.clear, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Spacer()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .songs:
            trackList(removable: false, emptyMessage: "No music. Use Add to Music on a YouTube playlist to add it here.")
        case .favorites:
            trackList(removable: false, emptyMessage: "No favorites yet. Open the menu on a song and choose Add to Favorites.")
        case .artists:
            groupBrowser(emptyMessage: "No artists yet.")
        case .collections:
            groupBrowser(emptyMessage: "No collections yet.")
        case .playlists:
            playlistBrowser
        }
    }

    // MARK: - Lists

    @ViewBuilder
    private func trackList(removable: Bool, emptyMessage: String) -> some View {
        if tracks.isEmpty {
            placeholder(emptyMessage)
        } else {
            List {
                // Offset ids because a playlist can contain the same track more than once.
                ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                    trackRow(track, index: index, removable: removable)
                }
            }
        }
    }

    @ViewBuilder
    private func groupBrowser(emptyMessage: String) -> some View {
        if let selectedGroup {
            VStack(alignment: .leading, spacing: 24) {
                detailHeader(selectedGroup.name)
                trackList(removable: false, emptyMessage: "No songs.")
            }
        } else if groups.isEmpty {
            placeholder(emptyMessage)
        } else {
            List {
                ForEach(groups) { group in
                    groupRow(group)
                }
            }
        }
    }

    @ViewBuilder
    private var playlistBrowser: some View {
        if let selectedPlaylist {
            VStack(alignment: .leading, spacing: 24) {
                detailHeader(selectedPlaylist.name)
                trackList(removable: true, emptyMessage: "This playlist is empty.")
            }
        } else if playlists.isEmpty {
            placeholder("No playlists yet. Create one from the web app.")
        } else {
            List {
                ForEach(playlists) { playlist in
                    playlistRow(playlist)
                }
            }
        }
    }

    @ViewBuilder
    private func placeholder(_ message: String) -> some View {
        if isLoading {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Text(message)
                .font(.title3)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func detailHeader(_ title: String) -> some View {
        HStack(spacing: 24) {
            Button {
                selectedGroup = nil
                selectedPlaylist = nil
                tracks = []
            } label: {
                Label("Back", systemImage: "chevron.left")
            }

            Text(title)
                .font(.title3)
                .lineLimit(1)

            Spacer()
        }
    }

    // MARK: - Rows

    /// The whole row is one focusable button, so selecting it always plays the track.
    /// The heart is only an indicator; favorites are changed from the context menu.
    private func trackRow(_ track: MyTubeMusicTrack, index: Int, removable: Bool) -> some View {
        Button {
            player.play(at: index, in: tracks)
        } label: {
            HStack(spacing: 20) {
                MyTubeArtworkView(imagePath: track.imageUrl, placeholderSystemName: "music.note")
                    .frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 4) {
                    Text(track.title)
                        .font(.headline)
                        .lineLimit(1)

                    if let artist = track.artist {
                        Text(artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                if player.currentTrack?.id == track.id {
                    Image(systemName: player.isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                        .foregroundStyle(.tint)
                }

                Image(systemName: track.favorite ? "heart.fill" : "heart")
                    .foregroundStyle(track.favorite ? Color.red : Color.secondary)
            }
        }
        .contextMenu {
            Button {
                toggleFavorite(track)
            } label: {
                Label(
                    track.favorite ? "Remove from Favorites" : "Add to Favorites",
                    systemImage: track.favorite ? "heart.slash" : "heart"
                )
            }

            Menu("Add to Playlist") {
                if playlists.isEmpty {
                    Text("No playlists")
                }

                ForEach(playlists) { playlist in
                    Button(playlist.name) {
                        addToPlaylist(track, playlist: playlist)
                    }
                }
            }

            if removable, let selectedPlaylist, let itemId = track.playlistItemId {
                Button("Remove from Playlist", role: .destructive) {
                    removeFromPlaylist(selectedPlaylist, itemId: itemId)
                }
            }
        }
    }

    private func groupRow(_ group: MyTubeMusicGroup) -> some View {
        Button {
            tracks = []
            selectedGroup = group
        } label: {
            HStack(spacing: 20) {
                MyTubeArtworkView(
                    imagePath: group.imageUrl,
                    placeholderSystemName: tab == .artists ? "person.wave.2" : "square.stack"
                )
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 4) {
                    Text(group.name)
                        .font(.headline)
                        .lineLimit(1)

                    Text("\(group.trackCount) tracks")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func playlistRow(_ playlist: MyTubeMusicPlaylist) -> some View {
        Button {
            tracks = []
            selectedPlaylist = playlist
        } label: {
            HStack(spacing: 20) {
                MyTubeArtworkView(imagePath: playlist.imageUrl, placeholderSystemName: "music.note.list")
                    .frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 4) {
                    Text(playlist.name)
                        .font(.headline)
                        .lineLimit(1)

                    Text("\(playlist.trackCount) tracks")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Now playing

    private func nowPlayingBar(_ track: MyTubeMusicTrack) -> some View {
        HStack(spacing: 32) {
            VStack(alignment: .leading, spacing: 4) {
                Text(track.title)
                    .font(.headline)
                    .lineLimit(1)

                if let playerError = player.errorMessage {
                    Text(playerError)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if let artist = track.artist {
                    Text(artist)
                        .font(.subheadline)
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
        }
        .padding(24)
        .background(.regularMaterial)
    }

    /// After a failed track, the play button retries that track.
    private var playPauseSymbol: String {
        if player.errorMessage != nil { return "arrow.clockwise" }
        return player.isPlaying ? "pause.fill" : "play.fill"
    }

    // MARK: - Actions

    private func toggleFavorite(_ track: MyTubeMusicTrack) {
        guard let index = tracks.firstIndex(where: { $0.id == track.id }) else { return }

        let newValue = !tracks[index].favorite
        tracks[index].favorite = newValue

        Task {
            do {
                try await MyTubeClient.shared.setMusicFavorite(trackId: track.id, favorite: newValue)
            } catch {
                if let index = tracks.firstIndex(where: { $0.id == track.id }) {
                    tracks[index].favorite = !newValue
                }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func addToPlaylist(_ track: MyTubeMusicTrack, playlist: MyTubeMusicPlaylist) {
        Task {
            do {
                try await MyTubeClient.shared.addTrackToMusicPlaylist(playlistId: playlist.id, trackId: track.id)
                await loadPlaylists()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func removeFromPlaylist(_ playlist: MyTubeMusicPlaylist, itemId: Int) {
        Task {
            do {
                try await MyTubeClient.shared.removeMusicPlaylistItem(playlistId: playlist.id, itemId: itemId)
                tracks.removeAll { $0.playlistItemId == itemId }
                await loadPlaylists()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func loadPlaylists() async {
        guard let loaded = try? await MyTubeClient.shared.getMusicPlaylists() else { return }
        playlists = loaded
    }

    private func loadCurrent() async {
        if tab == .songs, !searchText.isEmpty {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
        }

        isLoading = true

        do {
            switch tab {
            case .songs:
                tracks = try await MyTubeClient.shared.getMusicTracks(query: searchText)
            case .favorites:
                tracks = try await MyTubeClient.shared.getMusicFavorites()
            case .artists:
                if let selectedGroup {
                    tracks = try await MyTubeClient.shared.getMusicArtistTracks(artist: selectedGroup.name)
                } else {
                    groups = try await MyTubeClient.shared.getMusicArtists()
                }
            case .collections:
                if let selectedGroup {
                    tracks = try await MyTubeClient.shared.getMusicCollectionTracks(collection: selectedGroup.name)
                } else {
                    groups = try await MyTubeClient.shared.getMusicCollections()
                }
            case .playlists:
                if let selectedPlaylist {
                    let playlist = try await MyTubeClient.shared.getMusicPlaylist(playlistId: selectedPlaylist.id)
                    tracks = playlist.tracks ?? []
                } else {
                    playlists = try await MyTubeClient.shared.getMusicPlaylists()
                }
            }
            errorMessage = nil
        } catch {
            if !Task.isCancelled {
                errorMessage = error.localizedDescription
            }
        }

        isLoading = false
    }
}
