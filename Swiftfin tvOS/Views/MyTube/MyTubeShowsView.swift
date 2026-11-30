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

struct MyTubeShowsView: View {

    @Router
    private var router

    let isActive: Bool

    init(isActive: Bool = false) {
        self.isActive = isActive
    }

    @State
    private var data: MyTubeShowsHome?

    @State
    private var isLoading = false

    @State
    private var errorMessage: String?

    @State
    private var searchText = ""

    /// Title matches across the shows, or nil when not searching.
    private var searchResults: [MyTubeShow]? {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let home = data else { return nil }

        var seen = Set<String>()
        let all = home.allShows + home.recentlyAdded + home.genres.flatMap(\.shows)
        return all.filter { $0.title.localizedCaseInsensitiveContains(query) && seen.insert($0.id).inserted }
    }

    private func loadShows() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil

        do {
            data = try await MyTubeClient.shared.getShowsHome()
        } catch {
            errorMessage = error.localizedDescription
        }

        isLoading = false
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 20) {
            Text("Shows")
                .font(.title2)
                .fontWeight(.bold)

            Spacer()

            MyTubeSearchButton(text: $searchText, prompt: "Search shows")
        }
        .padding(.horizontal, 50)
        .padding(.top, 20)
    }

    private func hero(_ show: MyTubeShow) -> some View {
        MyTubeFeaturedHero(
            badge: "Featured Series",
            badgeTint: .purple.opacity(0.7),
            title: show.title,
            placeholderSystemName: "tv",
            posterPath: show.posterUrl,
            backdropPath: show.backdropUrl ?? show.posterUrl,
            rating: show.communityRating.flatMap { $0 > 0 ? $0 : nil },
            metadata: [show.startYear.map(String.init)].compactMap { $0 },
            genres: Array(show.genres.prefix(3)),
            overview: show.overview
        ) {
            Button {
                router.route(to: .myTubeShowDetail(show: show))
            } label: {
                Label("Episodes & Info", systemImage: "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
    }

    @ViewBuilder
    private func content(_ home: MyTubeShowsHome) -> some View {
        if let featured = home.featured {
            hero(featured)
        }

        if !home.continueWatching.isEmpty {
            MyTubeShelf(title: "Continue Watching") {
                ForEach(home.continueWatching) { item in
                    if let episode = item.currentEpisode {
                        MyTubeVideoCard(video: episode.asVideoItem)
                            .frame(width: MyTubeTileMetrics.width)
                    }
                }
            }
        }

        if !home.recentlyAdded.isEmpty {
            MyTubeShowShelf(title: "Recently Added Series", shows: home.recentlyAdded)
        }

        ForEach(home.genres) { shelf in
            if !shelf.shows.isEmpty {
                MyTubeShowShelf(title: shelf.genre, shows: shelf.shows)
            }
        }

        if !home.allShows.isEmpty {
            MyTubePosterGrid(title: "All TV Series") {
                ForEach(home.allShows) { show in
                    MyTubeShowCard(show: show)
                }
            }
        } else if !isLoading, errorMessage == nil {
            Text("No TV shows found. Sync Jellyfin from the web app to import shows.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 60)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                header

                if let errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 40))
                            .foregroundStyle(.yellow)
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("Retry") {
                            Task { await loadShows() }
                        }
                        .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 60)
                }

                if isLoading, data == nil {
                    HStack {
                        Spacer()
                        ProgressView().scaleEffect(1.2)
                        Spacer()
                    }
                    .padding(.vertical, 60)
                }

                if let searchResults {
                    if searchResults.isEmpty {
                        Text("No shows match your search.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 60)
                    } else {
                        MyTubePosterGrid(title: "Results") {
                            ForEach(searchResults) { show in
                                MyTubeShowCard(show: show)
                            }
                        }
                    }
                } else if let home = data {
                    content(home)
                }
            }
            .padding(.bottom, 60)
        }
        .task {
            if data == nil {
                await loadShows()
            }
        }
        .onChange(of: isActive) { _, active in
            guard active else { return }
            Task { @MainActor in
                await loadShows()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .myTubeFeedNeedsRefresh)) { _ in
            Task { @MainActor in
                await loadShows()
            }
        }
    }
}

private struct MyTubeShowCard: View {

    @Router
    private var router

    let show: MyTubeShow

    var body: some View {
        MyTubePosterCard(
            imagePath: show.posterUrl ?? show.backdropUrl,
            placeholderSystemName: "tv",
            title: show.title,
            subtitle: show.startYear.map(String.init),
            rating: show.communityRating
        ) {
            router.route(to: .myTubeShowDetail(show: show))
        }
    }
}

private struct MyTubeShowShelf: View {

    let title: String
    let shows: [MyTubeShow]

    var body: some View {
        MyTubeShelf(title: title) {
            ForEach(shows) { show in
                MyTubeShowCard(show: show)
            }
        }
    }
}

struct MyTubeShowDetailView: View {

    @Injected(\.currentUserSession)
    private var userSession

    @PlayMedia
    private var playMedia

    let show: MyTubeShow

    @State
    private var detail: MyTubeShowDetail?

    @State
    private var selectedSeason: Int = 1

    @State
    private var isLoading = false

    @State
    private var isPlaying = false

    @State
    private var detailError: String?

    @State
    private var actionError: String?

    private let columns = MyTubeTileMetrics.gridColumns

    private func loadDetail() async {
        guard !isLoading else { return }
        isLoading = true
        detailError = nil

        do {
            detail = try await MyTubeClient.shared.getShowDetail(showId: show.showId)
            if let seasons = detail?.seasons, !seasons.isEmpty {
                let currentlyWatching = seasons
                    .flatMap(\.episodes)
                    .filter { !$0.watched && $0.playbackPosition > 0 }
                    .max { lhs, rhs in
                        lhs.seasonNumber == rhs.seasonNumber
                            ? lhs.episodeNumber < rhs.episodeNumber
                            : lhs.seasonNumber < rhs.seasonNumber
                    }
                let nextEpisodeInProgress = detail?.nextEpisode.flatMap {
                    !$0.watched && $0.playbackPosition > 0 ? $0 : nil
                }
                selectedSeason = nextEpisodeInProgress?.seasonNumber
                    ?? currentlyWatching?.seasonNumber
                    ?? seasons.first(where: { $0.seasonNumber == 1 })?.seasonNumber
                    ?? seasons[0].seasonNumber
            }
        } catch {
            detailError = error.localizedDescription
        }

        isLoading = false
    }

    private func playNextEpisode() {
        guard !isPlaying, let episode = detail?.nextEpisode else { return }
        guard let userSession else {
            actionError = MyTubeError.noActiveServer.localizedDescription
            return
        }

        isPlaying = true
        Task { @MainActor in
            defer { isPlaying = false }
            do {
                let video = episode.asVideoItem
                let entry = try await userSession.getFullItem(id: video.jellyfinItemId)
                var configuration = MediaPlaybackConfiguration()
                if video.playbackPosition > 0, !video.watched {
                    configuration.startSeconds = .seconds(video.playbackPosition)
                }

                let snapshot = entry.snapshot
                let fallbackDuration = Double(snapshot.runTimeTicks ?? 0) / 10_000_000.0
                let duration = video.duration > 0 ? video.duration : fallbackDuration
                MyTubePlaybackTracker.shared.startTracking(videoId: video.videoId, duration: duration)
                playMedia(intent: PlaybackIntent(item: snapshot, configuration: configuration))
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                MyTubeDetailHeader(
                    title: detail?.title ?? show.title,
                    placeholderSystemName: "tv",
                    posterPath: detail?.posterUrl ?? show.posterUrl,
                    backdropPath: detail?.backdropUrl ?? show.backdropUrl ?? show.posterUrl,
                    rating: detail?.communityRating,
                    metadata: [
                        detail?.startYear.map(String.init),
                        detail.map { "\($0.totalEpisodes) episodes" }
                    ].compactMap { $0 },
                    genres: Array((detail?.genres ?? []).prefix(3)),
                    overview: detail?.overview ?? show.overview
                ) {
                    if let episode = detail?.nextEpisode {
                        Button(action: playNextEpisode) {
                            Label(
                                isPlaying
                                    ? "Loading..."
                                    : (episode.playbackPosition > 15 && !episode.watched ? "Resume" : "Play Next Episode"),
                                systemImage: "play.fill"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .disabled(isPlaying)
                    }
                }

                if let detailError {
                    Text("Show details could not be loaded: \(detailError)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 50)
                }

                if let seasons = detail?.seasons, !seasons.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Seasons")
                            .font(.title3)
                            .fontWeight(.bold)
                            .padding(.horizontal, 50)

                        MyTubeSeasonTabs(seasons: seasons, selection: $selectedSeason)
                    }

                    if let currentSeason = seasons.first(where: { $0.seasonNumber == selectedSeason }) {
                        VStack(alignment: .leading, spacing: 20) {
                            Text("\(currentSeason.seasonName) Episodes")
                                .font(.title3)
                                .fontWeight(.bold)
                                .padding(.horizontal, 50)

                            LazyVGrid(columns: columns, spacing: 40) {
                                ForEach(currentSeason.episodes) { episode in
                                    MyTubeVideoCard(video: episode.asVideoItem)
                                }
                            }
                            .padding(.horizontal, 50)
                            .focusEffectDisabled()
                        }
                    }
                }
            }
            .padding(.bottom, 60)
        }
        .task {
            await loadDetail()
        }
        .alert("MyTube", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button("OK", role: .cancel) {
                actionError = nil
            }
        } message: {
            Text(actionError ?? "")
        }
    }
}

private struct MyTubeSeasonTabButtonStyle: ButtonStyle {

    let isSelected: Bool
    let isFocused: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .foregroundStyle(foregroundColor)
            .background(backgroundColor, in: Capsule())
            .overlay {
                if isFocused && isSelected {
                    Capsule()
                        .stroke(Color.white, lineWidth: MyTubeTileMetrics.focusBorderWidth)
                }
            }
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.96 : (isFocused ? 1.04 : 1.0))
            .animation(.easeInOut(duration: 0.15), value: isFocused)
            .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
    }

    private var backgroundColor: Color {
        if isFocused {
            return isSelected ? Color.red : Color.white
        } else if isSelected {
            return Color.red
        } else {
            return Color.white.opacity(0.14)
        }
    }

    private var foregroundColor: Color {
        if isFocused {
            return isSelected ? Color.white : Color.black
        } else {
            return Color.white
        }
    }
}

private struct MyTubeSeasonTabs: View {

    let seasons: [MyTubeSeason]
    @Binding var selection: Int

    @FocusState
    private var focusedSeason: Int?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(seasons) { season in
                        let isSeasonFocused = focusedSeason == season.seasonNumber
                        let isSeasonSelected = selection == season.seasonNumber

                        Button {
                            selection = season.seasonNumber
                        } label: {
                            Text(season.seasonName)
                        }
                        .buttonStyle(MyTubeSeasonTabButtonStyle(
                            isSelected: isSeasonSelected,
                            isFocused: isSeasonFocused
                        ))
                        .focused($focusedSeason, equals: season.seasonNumber)
                        .focusEffectDisabled()
                        .id(season.seasonNumber)
                    }
                }
                .padding(.horizontal, 50)
                .focusEffectDisabled()
                .padding(.vertical, 12)
            }
            .focusSection()
            .focusEffectDisabled()
            .onAppear {
                proxy.scrollTo(selection, anchor: .center)
            }
            .onChange(of: selection) { _, selectedSeason in
                withAnimation {
                    proxy.scrollTo(selectedSeason, anchor: .center)
                }
            }
        }
    }
}
