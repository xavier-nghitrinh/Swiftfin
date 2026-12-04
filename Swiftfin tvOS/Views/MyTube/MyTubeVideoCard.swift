//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

// swiftlint:disable hard_coded_display_string

import FactoryKit
import JellyfinAPI
import SwiftUI

enum MyTubeTileMetrics {

    static let width: CGFloat = 420
    static let aspectRatio: CGFloat = 16.0 / 9.0
    static let cornerRadius: CGFloat = 12
    static let titleHeight: CGFloat = 64
    static let metadataHeight: CGFloat = 18
    static let channelBlockHeight: CGFloat = 40
    static let horizontalSpacing: CGFloat = 30
    static let focusBorderWidth: CGFloat = 4

    static var gridColumns: [GridItem] {
        Array(repeating: GridItem(.fixed(width), spacing: horizontalSpacing), count: 4)
    }
}

struct MyTubeTileButtonStyle: ButtonStyle {

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .animation(.easeInOut(duration: 0.15), value: configuration.isPressed)
    }
}

struct MyTubeTileButton<Content: View>: View {

    private let action: () -> Void
    private let content: (Bool) -> Content

    @FocusState
    private var isFocused: Bool

    init(action: @escaping () -> Void, @ViewBuilder content: @escaping (Bool) -> Content) {
        self.action = action
        self.content = content
    }

    var body: some View {
        Button(action: action) {
            content(isFocused)
        }
        .buttonStyle(MyTubeTileButtonStyle())
        .focused($isFocused)
        .focusEffectDisabled()
    }
}

struct MyTubeVideoCard: View {

    @Injected(\.currentUserSession)
    private var userSession

    @PlayMedia
    private var playMedia

    @Router
    private var router

    @State
    private var video: MyTubeVideo

    @State
    private var isLoading = false

    @State
    private var showPlaylistPicker = false

    @State
    private var musicPlaylists: [MyTubeMusicPlaylist] = []

    @State
    private var playlistError: String?

    var onStatusChanged: (() -> Void)?

    init(video: MyTubeVideo, onStatusChanged: (() -> Void)? = nil) {
        self._video = State(initialValue: video)
        self.onStatusChanged = onStatusChanged
    }

    private func play() {
        if video.jellyfinItemId.isEmpty {
            MyTubeYouTubePresenter.shared.play(videoId: video.videoId)
            return
        }

        guard !isLoading, let userSession else { return }
        isLoading = true

        Task { @MainActor in
            defer { isLoading = false }
            do {
                let entry = try await userSession.getFullItem(id: video.jellyfinItemId)
                var config = MediaPlaybackConfiguration()
                if video.playbackPosition > 0, !video.watched {
                    config.startSeconds = .seconds(video.playbackPosition)
                }

                let snapshot = entry.snapshot
                let ticks = snapshot.runTimeTicks ?? 0
                let fallbackDuration = Double(ticks) / 10_000_000.0
                let duration = video.duration > 0 ? video.duration : fallbackDuration

                let intent = PlaybackIntent(item: snapshot, configuration: config)

                MyTubePlaybackTracker.shared.startTracking(
                    videoId: video.videoId,
                    duration: duration
                )

                playMedia(intent: intent)
            } catch {
                print("MyTubeVideoCard: Failed to load item \(video.jellyfinItemId): \(error)")
            }
        }
    }

    private func toggleWatched() {
        let newStatus = !video.watched
        video.watched = newStatus
        if newStatus {
            video.playbackPosition = video.duration
        } else {
            video.playbackPosition = 0
        }

        Task { @MainActor in
            do {
                if newStatus {
                    try await MyTubeClient.shared.markWatched(videoId: video.videoId)
                } else {
                    try await MyTubeClient.shared.markUnwatched(videoId: video.videoId)
                }
                onStatusChanged?()
            } catch {
                print("Failed to toggle watched status: \(error)")
            }
        }
    }

    private func openPlaylistPicker() {
        Task { @MainActor in
            do {
                if MyTubeClient.shared.userId == nil {
                    _ = try await MyTubeClient.shared.resolveCurrentUser()
                }
                musicPlaylists = try await MyTubeClient.shared.getMusicPlaylists()
                playlistError = nil
            } catch {
                musicPlaylists = []
                playlistError = "Could not load playlists: \(error.localizedDescription)"
            }
            showPlaylistPicker = true
        }
    }

    private func goToChannel(channelId: String) {
        let channel = MyTubeYouTubeChannelResult(
            id: channelId,
            name: video.channelName ?? "Channel",
            thumbnailUrl: nil
        )
        router.route(to: .myTubeYouTubeListing(source: .channel(channel)))
    }

    private func addToPlaylist(_ playlist: MyTubeMusicPlaylist) {
        Task { @MainActor in
            do {
                try await MyTubeClient.shared.addTrackToMusicPlaylist(playlistId: playlist.id, trackId: video.videoId)
                showPlaylistPicker = false
            } catch {
                playlistError = "Could not add to \(playlist.name)."
            }
        }
    }

    private var playlistPicker: some View {
        NavigationStack {
            List {
                if let playlistError {
                    Text(playlistError)
                }

                if musicPlaylists.isEmpty, playlistError == nil {
                    Text("No playlists yet. Create one in the MyTube web app; tvOS can only add to existing playlists.")
                } else {
                    ForEach(musicPlaylists) { playlist in
                        Button(playlist.name) {
                            addToPlaylist(playlist)
                        }
                    }
                }
            }
            .navigationTitle("Add to Playlist")
        }
    }

    var body: some View {
        MyTubeTileButton(action: play) { isFocused in
            VStack(alignment: .leading, spacing: 8) {
                MyTubeThumbnailView(video: video, isFocused: isFocused)

                VStack(alignment: .leading, spacing: 8) {
                    Text(video.displayTitle)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(height: MyTubeTileMetrics.titleHeight, alignment: .topLeading)

                    VStack(alignment: .leading, spacing: 4) {
                        if let channelName = video.channelName, !channelName.isEmpty {
                            Text(channelName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        if !video.statsText.isEmpty {
                            Text(video.statsText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(height: MyTubeTileMetrics.channelBlockHeight, alignment: .topLeading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .contextMenu {
            Button {
                toggleWatched()
            } label: {
                Label(
                    video.watched ? "Mark as Unwatched" : "Mark as Watched",
                    systemImage: video.watched ? "eye.slash" : "checkmark.circle"
                )
            }

            if video.mediaType == "youtube" {
                Button {
                    openPlaylistPicker()
                } label: {
                    Label("Add to Playlist", systemImage: "text.badge.plus")
                }

                if let channelId = video.channelId, !channelId.isEmpty {
                    Button {
                        goToChannel(channelId: channelId)
                    } label: {
                        Label("Go to Channel", systemImage: "person.crop.circle")
                    }
                }
            }
        }
        .sheet(isPresented: $showPlaylistPicker) {
            playlistPicker
        }
    }
}
