//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

// swiftlint:disable hard_coded_display_string

import SwiftUI

/// Adds a song to one of the user's existing playlists. tvOS cannot create playlists, so the web app is pointed to when there are none.
/// The playlists load each time the sheet opens, so an error, an empty list, and a list that is still loading each show their own message.
struct MyTubeAddToPlaylistView: View {

    let trackId: String

    @Environment(\.dismiss)
    private var dismiss

    @State
    private var playlists: [MyTubeMusicPlaylist] = []

    @State
    private var isLoading = true

    @State
    private var loadError: String?

    @State
    private var addError: String?

    @State
    private var isAdding = false

    private func load() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }

        do {
            // Re-resolve each time so the list is scoped to the current user, not a stale or pending id from app start.
            _ = try await MyTubeClient.shared.resolveCurrentUser()
            playlists = try await MyTubeClient.shared.getMusicPlaylists()
        } catch {
            playlists = []
            loadError = "Could not load playlists: \(error.localizedDescription)"
        }
    }

    private func add(to playlist: MyTubeMusicPlaylist) async {
        isAdding = true
        addError = nil
        defer { isAdding = false }

        do {
            try await MyTubeClient.shared.addTrackToMusicPlaylist(playlistId: playlist.id, trackId: trackId)
            dismiss()
        } catch {
            addError = "Could not add to \(playlist.name)."
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if isLoading {
                    ProgressView()
                } else if let loadError {
                    Text(loadError)

                    Button("Try Again") {
                        Task { await load() }
                    }
                } else if playlists.isEmpty {
                    Text("No playlists yet. Create one in the MyTube web app; tvOS can only add to existing playlists.")
                } else {
                    ForEach(playlists) { playlist in
                        Button(playlist.name) {
                            Task { await add(to: playlist) }
                        }
                        .disabled(isAdding)
                    }
                }

                if let addError {
                    Text(addError)
                }
            }
            .navigationTitle("Add to Playlist")
        }
        .task {
            await load()
        }
    }
}
