//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

struct MyTubeMusicView: View {

    @ObservedObject
    private var player = MyTubeMusicPlayer.shared

    @State
    private var tracks: [MyTubeMusicTrack] = []

    @State
    private var isLoading = false

    @State
    private var errorMessage: String?

    @State
    private var searchText = ""

    var body: some View {
        List {
            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(.secondary)
                    Button("Retry") {
                        Task { await load(query: searchText) }
                    }
                }
            }

            ForEach(tracks) { track in
                trackRow(track)
            }
        }
        .overlay {
            if isLoading && tracks.isEmpty {
                ProgressView()
            } else if !isLoading && tracks.isEmpty && errorMessage == nil {
                Text("No music. Use Add to Music on a YouTube playlist to add it here.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(80)
            }
        }
        .searchable(text: $searchText, prompt: "Search music")
        .safeAreaInset(edge: .bottom) {
            if let track = player.currentTrack {
                nowPlayingBar(track)
            }
        }
        .task(id: searchText) {
            if !searchText.isEmpty {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
            }
            await load(query: searchText)
        }
    }

    private func trackRow(_ track: MyTubeMusicTrack) -> some View {
        HStack(spacing: 24) {
            Button {
                guard let index = tracks.firstIndex(where: { $0.id == track.id }) else { return }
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
                }
            }

            Button {
                toggleFavorite(track)
            } label: {
                Image(systemName: track.favorite ? "heart.fill" : "heart")
                    .foregroundStyle(track.favorite ? .red : .secondary)
            }
        }
    }

    private func nowPlayingBar(_ track: MyTubeMusicTrack) -> some View {
        HStack(spacing: 32) {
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

            Button {
                player.previous()
            } label: {
                Image(systemName: "backward.fill")
            }

            Button {
                player.togglePlayback()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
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
            }
        }
    }

    private func load(query: String) async {
        isLoading = true
        defer { isLoading = false }

        do {
            tracks = try await MyTubeClient.shared.getMusicTracks(query: query)
            errorMessage = nil
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }
}
