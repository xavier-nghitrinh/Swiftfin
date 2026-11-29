//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

// swiftlint:disable hard_coded_display_string

import SwiftUI

enum MyTubeYouTubeSource: Hashable {

    case channel(MyTubeYouTubeChannelResult)
    case playlist(MyTubeYouTubePlaylistResult)
}

struct MyTubeYouTubeListingView: View {

    @Router
    private var router

    @ObservedObject
    private var subscriptions = MyTubeYouTubeSubscriptionStore.shared

    let source: MyTubeYouTubeSource

    @State
    private var videos: [MyTubeVideo] = []

    @State
    private var playlists: [MyTubeYouTubePlaylistResult] = []

    @State
    private var offset = 0

    @State
    private var hasMore = false

    @State
    private var isLoading = false

    @State
    private var errorMessage: String?

    private let columns = MyTubeTileMetrics.gridColumns
    private let pageSize = 30

    private func fetchPage(offset: Int) async throws -> MyTubeYouTubeListingPage {
        switch source {
        case let .channel(channel):
            return try await MyTubeClient.shared.getChannelVideos(channelId: channel.id, offset: offset, limit: pageSize)
        case let .playlist(playlist):
            return try await MyTubeClient.shared.getPlaylistVideos(playlistId: playlist.id, offset: offset, limit: pageSize)
        }
    }

    private func loadPage(reset: Bool = false) async {
        guard !isLoading else { return }
        if !reset, !hasMore { return }

        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        if reset {
            offset = 0
            videos = []

            if case let .channel(channel) = source {
                playlists = (try? await MyTubeClient.shared.getChannelPlaylists(channelId: channel.id)) ?? []
            }
        }

        do {
            let page = try await fetchPage(offset: offset)
            videos.append(contentsOf: page.videos.map(\.asVideo))
            offset += page.videos.count
            hasMore = page.hasMore
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @ViewBuilder
    private var header: some View {
        switch source {
        case let .channel(channel):
            HStack(spacing: 24) {
                MyTubeArtworkView(imagePath: channel.thumbnailUrl, placeholderSystemName: "person.circle")
                    .frame(width: 90, height: 90)
                    .clipShape(Circle())

                Text(channel.name)
                    .font(.title)
                    .fontWeight(.bold)

                Spacer()

                MyTubeYouTubeSubscribeButton(
                    kind: "channel",
                    sourceId: channel.id,
                    title: channel.name,
                    thumbnailUrl: channel.thumbnailUrl,
                    channelName: channel.name
                )
            }

        case let .playlist(playlist):
            HStack(alignment: .center, spacing: 24) {
                MyTubeArtworkView(imagePath: playlist.thumbnailUrl, placeholderSystemName: "music.note.list")
                    .frame(width: 320, height: 180)
                    .clipShape(RoundedRectangle(cornerRadius: MyTubeTileMetrics.cornerRadius))

                VStack(alignment: .leading, spacing: 8) {
                    Text(playlist.title)
                        .font(.title2)
                        .fontWeight(.bold)
                        .lineLimit(2)

                    Text([playlist.channelName, "\(playlist.videoCount) videos"].compactMap { $0 }.joined(separator: " • "))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                MyTubeYouTubeSubscribeButton(
                    kind: "playlist",
                    sourceId: playlist.id,
                    title: playlist.title,
                    thumbnailUrl: playlist.thumbnailUrl,
                    channelName: playlist.channelName
                )
            }
        }
    }

    private var playlistRow: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Playlists")
                .font(.title3)
                .fontWeight(.bold)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: MyTubeTileMetrics.horizontalSpacing) {
                    ForEach(playlists) { playlist in
                        MyTubeTileButton(action: {
                            router.route(to: .myTubeYouTubeListing(source: .playlist(playlist)))
                        }) { isFocused in
                            VStack(alignment: .leading, spacing: 8) {
                                MyTubeArtworkView(imagePath: playlist.thumbnailUrl, placeholderSystemName: "music.note.list")
                                    .frame(width: 320, height: 180)
                                    .clipShape(RoundedRectangle(cornerRadius: MyTubeTileMetrics.cornerRadius))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: MyTubeTileMetrics.cornerRadius)
                                            .stroke(isFocused ? Color.white : .clear, lineWidth: MyTubeTileMetrics.focusBorderWidth)
                                            .allowsHitTesting(false)
                                    }

                                Text(playlist.title)
                                    .font(.caption)
                                    .fontWeight(.semibold)
                                    .lineLimit(2)
                                    .frame(width: 320, alignment: .leading)

                                Text("\(playlist.videoCount) videos")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(.vertical, 30)
            }
            .focusEffectDisabled()
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                header
                    .padding(.horizontal, 50)
                    .padding(.top, 20)

                if !playlists.isEmpty {
                    playlistRow
                }

                if let errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 40))
                            .foregroundStyle(.yellow)
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("Retry") {
                            Task { await loadPage(reset: true) }
                        }
                        .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 60)
                }

                LazyVGrid(columns: columns, spacing: 40) {
                    ForEach(videos) { video in
                        MyTubeVideoCard(video: video)
                            .onAppear {
                                if video.id == videos.last?.id, hasMore {
                                    Task { @MainActor in await loadPage() }
                                }
                            }
                    }
                }
                .padding(.horizontal, 50)
                .focusEffectDisabled()

                if isLoading {
                    HStack {
                        Spacer()
                        ProgressView()
                            .scaleEffect(1.2)
                        Spacer()
                    }
                    .padding(.vertical, 40)
                } else if videos.isEmpty, errorMessage == nil {
                    VStack(spacing: 12) {
                        Image(systemName: "play.slash")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)
                        Text("No videos found")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 60)
                }
            }
            .padding(.bottom, 60)
        }
        .task {
            await subscriptions.load()
            await loadPage(reset: true)
        }
    }
}
