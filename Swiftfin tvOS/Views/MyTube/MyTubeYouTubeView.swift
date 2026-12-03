//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

// swiftlint:disable hard_coded_display_string

import SwiftUI

enum MyTubeYouTubeSearchKind: String, CaseIterable, Identifiable {

    case videos
    case channels
    case playlists

    var id: String { rawValue }

    var title: String {
        switch self {
        case .videos:
            return "Videos"
        case .channels:
            return "Channels"
        case .playlists:
            return "Playlists"
        }
    }
}

struct MyTubeYouTubeView: View {

    @Router
    private var router

    @AppStorage("myTubeUnwatchedOnly")
    private var unplayedOnly: Bool = true

    let isActive: Bool

    init(isActive: Bool = false) {
        self.isActive = isActive
    }

    @State
    private var continueWatching: [MyTubeVideo] = []

    @State
    private var continueMode: MyTubeContinueMode = .inProgress

    @State
    private var hasLoadedContinueWatching = false

    @State
    private var feedVideos: [MyTubeVideo] = []

    @State
    private var feedOffset = 0

    @State
    private var feedHasMore = false

    @State
    private var isLoadingFeed = false

    @State
    private var feedError: String?

    @State
    private var searchText = ""

    @State
    private var searchTask: Task<Void, Never>?

    @State
    private var searchKind: MyTubeYouTubeSearchKind = .videos

    @State
    private var videoResults: [MyTubeVideo] = []

    @State
    private var channelResults: [MyTubeYouTubeChannelResult] = []

    @State
    private var playlistResults: [MyTubeYouTubePlaylistResult] = []

    @State
    private var searchOffset = 0

    @State
    private var searchHasMore = false

    @State
    private var isSearching = false

    @State
    private var searchError: String?

    private let columns = MyTubeTileMetrics.gridColumns
    private let pageSize = 20

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearchActive: Bool {
        !trimmedQuery.isEmpty
    }

    // MARK: - Feed

    private func loadContinueWatching() async {
        let mode = continueMode
        let items = (try? await MyTubeClient.shared.getContinueWatching(mode: mode))?.items ?? []
        // Ignore responses for a tab the user has already left.
        guard mode == continueMode else { return }
        continueWatching = items
        hasLoadedContinueWatching = true
    }

    private func loadFeed(reset: Bool = false) async {
        guard !isLoadingFeed else { return }
        if !reset, !feedHasMore { return }

        isLoadingFeed = true
        feedError = nil
        defer { isLoadingFeed = false }

        if reset {
            feedOffset = 0
            await loadContinueWatching()
        }

        do {
            let response = try await MyTubeClient.shared.getHomeFeed(
                unplayedOnly: unplayedOnly,
                limit: pageSize,
                offset: feedOffset
            )

            if reset {
                feedVideos = response.items
            } else {
                feedVideos.append(contentsOf: response.items)
            }
            feedOffset += response.items.count
            feedHasMore = response.hasMore
        } catch {
            feedError = error.localizedDescription
        }
    }

    // MARK: - Search

    private func scheduleSearch() {
        searchTask?.cancel()

        guard isSearchActive else {
            clearSearchResults()
            return
        }

        searchTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            await runSearch(reset: true)
        }
    }

    private func clearSearchResults() {
        videoResults = []
        channelResults = []
        playlistResults = []
        searchOffset = 0
        searchHasMore = false
        searchError = nil
    }

    private func runSearch(reset: Bool) async {
        let query = trimmedQuery
        guard !query.isEmpty else { return }
        if !reset, !searchHasMore { return }

        isSearching = true
        searchError = nil
        defer { isSearching = false }

        if reset {
            searchOffset = 0
            videoResults = []

            async let channels = try? await MyTubeClient.shared.searchChannels(query: query)
            async let playlists = try? await MyTubeClient.shared.searchPlaylists(query: query)
            let channelHits = await channels ?? []
            let playlistHits = await playlists ?? []

            guard query == trimmedQuery else { return }
            channelResults = channelHits
            playlistResults = playlistHits
        }

        do {
            let page = try await MyTubeClient.shared.searchVideos(query: query, offset: searchOffset, limit: pageSize)
            guard query == trimmedQuery else { return }

            let mapped = page.videos.map(\.asVideo)
            if reset {
                videoResults = mapped
            } else {
                videoResults.append(contentsOf: mapped)
            }
            searchOffset += page.videos.count
            searchHasMore = page.hasMore
        } catch {
            guard query == trimmedQuery else { return }
            searchError = error.localizedDescription
        }
    }

    // MARK: - Subviews

    @ViewBuilder
    private func filterChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.callout)
                .fontWeight(selected ? .bold : .regular)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
        }
        .buttonStyle(.borderedProminent)
        .tint(selected ? Color.red : Color(white: 0.25))
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 20) {
            Text(isSearchActive ? "Search YouTube" : "YouTube")
                .font(.title2)
                .fontWeight(.bold)

            if isSearchActive {
                HStack(spacing: 12) {
                    ForEach(MyTubeYouTubeSearchKind.allCases) { kind in
                        filterChip(title: kind.title, selected: searchKind == kind) {
                            searchKind = kind
                        }
                    }
                }
            } else {
                HStack(spacing: 12) {
                    filterChip(title: "Unwatched", selected: unplayedOnly) {
                        unplayedOnly = true
                        Task { await loadFeed(reset: true) }
                    }
                    filterChip(title: "All Videos", selected: !unplayedOnly) {
                        unplayedOnly = false
                        Task { await loadFeed(reset: true) }
                    }
                }
            }

            Spacer()

            MyTubeSearchButton(text: $searchText, prompt: "Search YouTube")
        }
        .padding(.horizontal, 50)
        .padding(.top, 20)
    }

    private func errorView(_ message: String, retry: @escaping () -> Void) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40))
                .foregroundStyle(.yellow)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
            Button("Retry", action: retry)
                .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }

    private func emptyView(icon: String, title: String, message: String?) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 50))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            if let message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 80)
    }

    private var loadingIndicator: some View {
        HStack {
            Spacer()
            ProgressView()
                .scaleEffect(1.2)
            Spacer()
        }
        .padding(.vertical, 40)
    }

    private func videoGrid(
        _ items: [MyTubeVideo],
        hasMore: Bool,
        onLoadMore: @escaping () async -> Void,
        onStatusChanged: ((MyTubeVideo) -> Void)? = nil
    ) -> some View {
        LazyVGrid(columns: columns, spacing: 40) {
            ForEach(items) { video in
                MyTubeVideoCard(video: video) {
                    onStatusChanged?(video)
                }
                .onAppear {
                    if video.id == items.last?.id, hasMore {
                        Task { @MainActor in await onLoadMore() }
                    }
                }
            }
        }
        .padding(.horizontal, 50)
        .focusEffectDisabled()
    }

    private var continueWatchingRow: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 32) {
                ForEach(MyTubeContinueMode.allCases) { mode in
                    Button {
                        guard mode != continueMode else { return }
                        continueMode = mode
                        Task { await loadContinueWatching() }
                    } label: {
                        Text(mode.title)
                            .font(.title3)
                            .fontWeight(.bold)
                            .foregroundStyle(mode == continueMode ? .primary : .secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 50)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: MyTubeTileMetrics.horizontalSpacing) {
                    if continueWatching.isEmpty {
                        Text(continueMode == .recent ? "No recently watched videos yet." : "Nothing in progress.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(continueWatching) { video in
                        MyTubeVideoCard(video: video)
                            .frame(width: MyTubeTileMetrics.width)
                    }
                }
                .padding(.horizontal, 50)
                .padding(.vertical, 30)
            }
            .focusEffectDisabled()
        }
    }

    @ViewBuilder
    private var feedContent: some View {
        if let feedError {
            errorView(feedError) {
                Task { await loadFeed(reset: true) }
            }
        }

        if !isLoadingFeed, feedVideos.isEmpty, feedError == nil {
            emptyView(
                icon: "play.slash",
                title: "No videos found",
                message: unplayedOnly ? "You're all caught up!" : "No videos in your feed yet."
            )
        }

        // Shown once loaded, so both tabs stay reachable even when one list is empty.
        if hasLoadedContinueWatching {
            continueWatchingRow
        }

        videoGrid(
            feedVideos,
            hasMore: feedHasMore,
            onLoadMore: { await loadFeed() },
            onStatusChanged: { video in
                if unplayedOnly {
                    feedVideos.removeAll { $0.videoId == video.videoId }
                }
            }
        )

        if isLoadingFeed {
            loadingIndicator
        }
    }

    private var channelGrid: some View {
        LazyVGrid(columns: columns, spacing: 40) {
            ForEach(channelResults) { channel in
                VStack(spacing: 16) {
                    MyTubeTileButton(action: {
                        router.route(to: .myTubeYouTubeListing(source: .channel(channel)))
                    }) { isFocused in
                        VStack(spacing: 12) {
                            MyTubeArtworkView(imagePath: channel.thumbnailUrl, placeholderSystemName: "person.circle")
                                .frame(width: 140, height: 140)
                                .clipShape(Circle())
                                .overlay {
                                    Circle()
                                        .stroke(isFocused ? Color.white : .clear, lineWidth: MyTubeTileMetrics.focusBorderWidth)
                                        .allowsHitTesting(false)
                                }

                            Text(channel.name)
                                .font(.caption)
                                .fontWeight(.semibold)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                    }

                    MyTubeYouTubeSubscribeButton(
                        kind: "channel",
                        sourceId: channel.id,
                        title: channel.name,
                        thumbnailUrl: channel.thumbnailUrl,
                        channelName: channel.name
                    )
                }
            }
        }
        .padding(.horizontal, 50)
        .focusEffectDisabled()
    }

    private var playlistList: some View {
        VStack(alignment: .leading, spacing: 30) {
            ForEach(playlistResults) { playlist in
                HStack(spacing: 24) {
                    MyTubeTileButton(action: {
                        router.route(to: .myTubeYouTubeListing(source: .playlist(playlist)))
                    }) { isFocused in
                        HStack(spacing: 24) {
                            MyTubeArtworkView(imagePath: playlist.thumbnailUrl, placeholderSystemName: "music.note.list")
                                .frame(width: 320, height: 180)
                                .clipShape(RoundedRectangle(cornerRadius: MyTubeTileMetrics.cornerRadius))
                                .overlay {
                                    RoundedRectangle(cornerRadius: MyTubeTileMetrics.cornerRadius)
                                        .stroke(isFocused ? Color.white : .clear, lineWidth: MyTubeTileMetrics.focusBorderWidth)
                                        .allowsHitTesting(false)
                                }

                            VStack(alignment: .leading, spacing: 8) {
                                Text(playlist.title)
                                    .font(.headline)
                                    .lineLimit(2)
                                Text([playlist.channelName, "\(playlist.videoCount) videos"].compactMap { $0 }.joined(separator: " • "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                    }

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
        .padding(.horizontal, 50)
    }

    @ViewBuilder
    private var searchContent: some View {
        if let searchError {
            errorView(searchError) {
                Task { await runSearch(reset: true) }
            }
        }

        switch searchKind {
        case .videos:
            if !isSearching, videoResults.isEmpty, searchError == nil {
                emptyView(icon: "magnifyingglass", title: "No results for \"\(trimmedQuery)\"", message: nil)
            }
            videoGrid(
                videoResults,
                hasMore: searchHasMore,
                onLoadMore: { await runSearch(reset: false) }
            )
        case .channels:
            if !isSearching, channelResults.isEmpty {
                emptyView(icon: "person.2.slash", title: "No channels found", message: nil)
            }
            channelGrid
        case .playlists:
            if !isSearching, playlistResults.isEmpty {
                emptyView(icon: "music.note.list", title: "No playlists found", message: nil)
            }
            playlistList
        }

        if isSearching {
            loadingIndicator
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                header

                if isSearchActive {
                    searchContent
                } else {
                    feedContent
                }
            }
            .padding(.bottom, 60)
        }
        .onChange(of: searchText) { _, _ in
            scheduleSearch()
        }
        .task {
            await MyTubeYouTubeSubscriptionStore.shared.load()
            await loadFeed(reset: true)
        }
        .onChange(of: isActive) { _, active in
            guard active else { return }
            Task { @MainActor in
                await loadFeed(reset: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .myTubeFeedNeedsRefresh)) { _ in
            Task { @MainActor in
                await loadFeed(reset: true)
            }
        }
    }
}
