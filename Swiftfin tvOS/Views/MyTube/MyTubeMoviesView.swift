//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

// swiftlint:disable hard_coded_display_string

import SwiftUI

struct MyTubeMoviesView: View {

    @Router
    private var router

    @AppStorage("myTubeUnwatchedOnly")
    private var unplayedOnly: Bool = true

    let isActive: Bool

    init(isActive: Bool = false) {
        self.isActive = isActive
    }

    @State
    private var data: MyTubeMoviesHome?

    @State
    private var isLoading = false

    @State
    private var errorMessage: String?

    @State
    private var searchText = ""

    /// Title matches across every loaded movie, or nil when not searching.
    private var searchResults: [MyTubeMovie]? {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let home = data else { return nil }

        var seen = Set<String>()
        let all = home.allMovies + home.continueWatching + home.recentlyAdded + home.genres.flatMap(\.movies)
        return all.filter { $0.title.localizedCaseInsensitiveContains(query) && seen.insert($0.id).inserted }
    }

    private func loadMovies() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil

        do {
            data = try await MyTubeClient.shared.getMoviesHome(filter: unplayedOnly ? "unwatched" : "all")
        } catch {
            errorMessage = error.localizedDescription
        }

        isLoading = false
    }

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
            Text("Movies")
                .font(.title2)
                .fontWeight(.bold)

            HStack(spacing: 12) {
                filterChip(title: "Unwatched", selected: unplayedOnly) {
                    unplayedOnly = true
                    Task { await loadMovies() }
                }
                filterChip(title: "All Videos", selected: !unplayedOnly) {
                    unplayedOnly = false
                    Task { await loadMovies() }
                }
            }

            Spacer()

            MyTubeSearchButton(text: $searchText, prompt: "Search movies")
        }
        .padding(.horizontal, 50)
        .padding(.top, 20)
    }

    private func hero(_ movie: MyTubeMovie, related: [MyTubeMovie]) -> some View {
        MyTubeFeaturedHero(
            badge: "Featured Movie",
            badgeTint: .red.opacity(0.7),
            title: movie.title,
            placeholderSystemName: "film",
            posterPath: movie.posterUrl,
            backdropPath: movie.backdropUrl ?? movie.posterUrl,
            rating: movie.communityRating.flatMap { $0 > 0 ? $0 : nil },
            metadata: [movie.releaseYear.map(String.init), MyTubeFormat.duration(movie.duration)].compactMap { $0 },
            genres: Array(movie.genres.prefix(3)),
            overview: movie.overview
        ) {
            MyTubeMoviePlayButton(movie: movie)

            Button {
                router.route(to: .myTubeMovieDetail(movie: movie, relatedMovies: related))
            } label: {
                Label("Details", systemImage: "info.circle")
            }
            .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private func content(_ home: MyTubeMoviesHome) -> some View {
        if let featured = home.featured {
            hero(featured, related: home.recentlyAdded)
        }

        if !home.continueWatching.isEmpty {
            MyTubeMovieShelf(title: "Continue Watching", movies: home.continueWatching)
        }

        if !home.recentlyAdded.isEmpty {
            MyTubeMovieShelf(title: "Recently Added Movies", movies: home.recentlyAdded)
        }

        ForEach(home.genres) { shelf in
            if !shelf.movies.isEmpty {
                MyTubeMovieShelf(title: shelf.genre, movies: shelf.movies)
            }
        }

        if !home.allMovies.isEmpty {
            MyTubePosterGrid(title: "All Movies") {
                ForEach(home.allMovies) { movie in
                    MyTubeMovieCard(movie: movie, related: [])
                }
            }
        } else if !isLoading, errorMessage == nil {
            Text("No movies found. Sync Jellyfin from the web app to import movies.")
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
                            Task { await loadMovies() }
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
                        Text("No movies match your search.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 60)
                    } else {
                        MyTubePosterGrid(title: "Results") {
                            ForEach(searchResults) { movie in
                                MyTubeMovieCard(movie: movie, related: [])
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
                await loadMovies()
            }
        }
        .onChange(of: isActive) { _, active in
            guard active else { return }
            Task { @MainActor in
                await loadMovies()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .myTubeFeedNeedsRefresh)) { _ in
            Task { @MainActor in
                await loadMovies()
            }
        }
    }
}

struct MyTubeMovieCard: View {

    @Router
    private var router

    let movie: MyTubeMovie
    let related: [MyTubeMovie]

    private var subtitle: String {
        [movie.releaseYear.map(String.init), MyTubeFormat.duration(movie.duration)]
            .compactMap { $0 }
            .joined(separator: " • ")
    }

    private var progress: Double {
        movie.duration > 0 ? movie.playbackPosition / movie.duration : 0
    }

    var body: some View {
        MyTubePosterCard(
            imagePath: movie.posterUrl ?? movie.backdropUrl,
            placeholderSystemName: "film",
            title: movie.title,
            subtitle: subtitle,
            rating: movie.communityRating,
            watched: movie.watched,
            progress: progress
        ) {
            router.route(to: .myTubeMovieDetail(movie: movie, relatedMovies: related))
        }
    }
}

private struct MyTubeMovieShelf: View {

    let title: String
    let movies: [MyTubeMovie]

    var body: some View {
        MyTubeShelf(title: title) {
            ForEach(movies) { movie in
                MyTubeMovieCard(movie: movie, related: movies)
            }
        }
    }
}

struct MyTubeMovieDetailView: View {

    let movie: MyTubeMovie
    let relatedMovies: [MyTubeMovie]

    @State
    private var movieDetail: MyTubeMovie?

    @State
    private var isUpdatingStatus = false

    @State
    private var actionError: String?

    @State
    private var detailError: String?

    private var displayMovie: MyTubeMovie {
        movieDetail ?? movie
    }

    private var recommendations: [MyTubeMovie] {
        let detailedRecommendations = movieDetail?.recommendations ?? []
        let source = detailedRecommendations.isEmpty ? relatedMovies : detailedRecommendations
        return source.filter { $0.movieId != movie.movieId }
    }

    private func loadMovieDetail() async {
        do {
            movieDetail = try await MyTubeClient.shared.getMovieDetail(movieId: movie.movieId)
        } catch {
            detailError = error.localizedDescription
        }
    }

    private func toggleWatched() {
        guard !isUpdatingStatus else { return }
        let markWatched = !displayMovie.watched
        let movieId = displayMovie.movieId
        isUpdatingStatus = true

        Task { @MainActor in
            defer { isUpdatingStatus = false }
            do {
                if markWatched {
                    try await MyTubeClient.shared.markWatched(videoId: movieId)
                } else {
                    try await MyTubeClient.shared.markUnwatched(videoId: movieId)
                }

                var updatedMovie = displayMovie
                updatedMovie.watched = markWatched
                updatedMovie.playbackPosition = markWatched ? updatedMovie.duration : 0
                movieDetail = updatedMovie
                NotificationCenter.default.post(name: .myTubeFeedNeedsRefresh, object: nil)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                MyTubeDetailHeader(
                    title: displayMovie.title,
                    placeholderSystemName: "film",
                    posterPath: displayMovie.posterUrl,
                    backdropPath: displayMovie.backdropUrl ?? displayMovie.posterUrl,
                    rating: displayMovie.communityRating,
                    metadata: [
                        displayMovie.releaseYear.map(String.init),
                        displayMovie.asVideoItem.formattedDuration
                    ].compactMap { $0 }.filter { !$0.isEmpty },
                    genres: Array(displayMovie.genres.prefix(3)),
                    overview: displayMovie.overview
                ) {
                    MyTubeMoviePlayButton(movie: displayMovie)

                    Button(action: toggleWatched) {
                        Label(
                            displayMovie.watched ? "Mark Unwatched" : "Mark Watched",
                            systemImage: displayMovie.watched ? "eye.slash" : "checkmark"
                        )
                    }
                    .buttonStyle(.bordered)
                    .disabled(isUpdatingStatus)
                }

                if let detailError {
                    Text("Additional movie details could not be loaded: \(detailError)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 50)
                }

                if !recommendations.isEmpty {
                    MyTubeShelf(title: "More Like This") {
                        ForEach(recommendations) { recommendation in
                            MyTubeMovieCard(movie: recommendation, related: recommendations)
                        }
                    }
                }
            }
            .padding(.bottom, 60)
        }
        .task {
            await loadMovieDetail()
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
