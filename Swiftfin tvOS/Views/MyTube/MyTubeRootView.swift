//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

// swiftlint:disable hard_coded_display_string

import Defaults
import FactoryKit
import JellyfinAPI
import SwiftUI

struct MyTubeRootView: View {

    @Binding
    private var pendingTopShelfURL: URL?

    @Injected(\.currentUserSession)
    private var userSession

    @PlayMedia
    private var playMedia

    enum MyTubeTab: String, CaseIterable, Identifiable {
        case youtube
        case music
        case movies
        case shows
        case settings

        var id: String { rawValue }
    }

    @State
    private var selectedTab: MyTubeTab = .youtube

    @ObservedObject
    private var youTubePresenter = MyTubeYouTubePresenter.shared

    @State
    private var topShelfError: String?

    @State
    private var isRefreshingTopShelf = false

    @State
    private var isUserResolved = false

    @State
    private var userErrorMessage: String?

    init(pendingTopShelfURL: Binding<URL?>) {
        self._pendingTopShelfURL = pendingTopShelfURL
    }

    private func resolveUser() async {
        userErrorMessage = nil

        do {
            let userId = try await MyTubeClient.shared.resolveCurrentUser()
            MyTubeTopShelfCache.updateUserId(userId)
            isUserResolved = true
        } catch {
            MyTubeTopShelfCache.updateUserId(nil)
            userErrorMessage = error.localizedDescription
        }
    }

    private func refreshTopShelf() async {
        guard !isRefreshingTopShelf else { return }
        guard let host = userSession?.server.effectiveServerURL.host else { return }

        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = 8000
        guard let imageBaseURL = components.url else { return }

        isRefreshingTopShelf = true
        defer { isRefreshingTopShelf = false }

        do {
            let movies = try await MyTubeClient.shared.getMoviesHome()
            let shows = try await MyTubeClient.shared.getShowsHome()
            let youTube = try await MyTubeClient.shared.getContinueWatching().items
            try MyTubeTopShelfCache.update(
                movies: movies,
                shows: shows,
                youTube: youTube,
                imageBaseURL: imageBaseURL
            )
        } catch {
            print("MyTube Top Shelf refresh failed: \(error.localizedDescription)")
        }
    }

    private func playTopShelfItem(from url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems,
              let videoId = queryItems.first(where: { $0.name == "videoId" })?.value,
              !videoId.isEmpty else {
            topShelfError = "The selected Continue Watching item is invalid."
            return
        }

        // YouTube items carry no Jellyfin ID; the presenter resumes from the saved position.
        let jellyfinItemId = queryItems.first(where: { $0.name == "jellyfinItemId" })?.value ?? ""
        if jellyfinItemId.isEmpty {
            MyTubeYouTubePresenter.shared.play(videoId: videoId)
            return
        }

        guard let positionString = queryItems.first(where: { $0.name == "position" })?.value,
              let position = Double(positionString),
              let durationString = queryItems.first(where: { $0.name == "duration" })?.value,
              let duration = Double(durationString) else {
            topShelfError = "The selected Continue Watching item is invalid."
            return
        }

        guard let userSession else {
            topShelfError = MyTubeError.noActiveServer.localizedDescription
            return
        }

        Task { @MainActor in
            do {
                let entry = try await userSession.getFullItem(id: jellyfinItemId)
                var configuration = MediaPlaybackConfiguration()
                if position > 0 {
                    configuration.startSeconds = .seconds(position)
                }

                let snapshot = entry.snapshot
                let itemDuration = Double(snapshot.runTimeTicks ?? 0) / 10_000_000.0
                MyTubePlaybackTracker.shared.startTracking(
                    videoId: videoId,
                    duration: duration > 0 ? duration : itemDuration
                )
                playMedia(intent: PlaybackIntent(item: snapshot, configuration: configuration))
            } catch {
                topShelfError = error.localizedDescription
            }
        }
    }

    @StateObject
    private var youTubeCoordinator = NavigationCoordinator()

    @StateObject
    private var musicCoordinator = NavigationCoordinator()

    @StateObject
    private var moviesCoordinator = NavigationCoordinator()

    @StateObject
    private var showsCoordinator = NavigationCoordinator()

    @StateObject
    private var settingsCoordinator = NavigationCoordinator()

    @ContentBuilder
    private var tabViewContent: some View {
        TabView(selection: $selectedTab) {
            // 1. YouTube (home feed, search, channels, playlists)
            SwiftUI.Tab(value: MyTubeTab.youtube) {
                NavigationInjectionView(coordinator: youTubeCoordinator) {
                    MyTubeYouTubeView(isActive: selectedTab == .youtube)
                }
            } label: {
                Label("YouTube", systemImage: "play.rectangle.fill")
            }

            // 2. Music
            SwiftUI.Tab(value: MyTubeTab.music) {
                NavigationInjectionView(coordinator: musicCoordinator) {
                    MyTubeMusicView()
                }
            } label: {
                Label("Music", systemImage: "music.note")
            }

            // 3. Movies
            SwiftUI.Tab(value: MyTubeTab.movies) {
                NavigationInjectionView(coordinator: moviesCoordinator) {
                    MyTubeMoviesView(isActive: selectedTab == .movies)
                }
            } label: {
                Label("Movies", systemImage: "film.fill")
            }

            // 4. Shows
            SwiftUI.Tab(value: MyTubeTab.shows) {
                NavigationInjectionView(coordinator: showsCoordinator) {
                    MyTubeShowsView(isActive: selectedTab == .shows)
                }
            } label: {
                Label("Shows", systemImage: "tv.fill")
            }

            // 5. Settings (Jellyfin settings and manual sync)
            SwiftUI.Tab(value: MyTubeTab.settings) {
                NavigationInjectionView(coordinator: settingsCoordinator) {
                    MyTubeSettingsView()
                }
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
        }
    }

    @ViewBuilder
    private var userResolutionContent: some View {
        if let userErrorMessage {
            VStack(spacing: 24) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 40))
                    .foregroundStyle(.yellow)
                Text(userErrorMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("Retry") {
                    Task { await resolveUser() }
                }
                .buttonStyle(.bordered)
            }
        } else {
            ProgressView()
                .scaleEffect(1.2)
        }
    }

    var body: some View {
        Group {
            if isUserResolved {
                tabViewContent
                    .tabViewStyle(.tabBarOnly)
                    .task {
                        await refreshTopShelf()
                        if let url = pendingTopShelfURL {
                            pendingTopShelfURL = nil
                            playTopShelfItem(from: url)
                        }
                    }
                    .onChange(of: pendingTopShelfURL) { _, url in
                        guard let url else { return }
                        pendingTopShelfURL = nil
                        playTopShelfItem(from: url)
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .myTubeFeedNeedsRefresh)) { _ in
                        Task { @MainActor in
                            await refreshTopShelf()
                        }
                    }
                    .fullScreenCover(item: $youTubePresenter.launch) { launch in
                        MyTubeYouTubePlayerView(videoId: launch.videoId)
                    }
                    .myTubeNowPlayingCover()
            } else {
                userResolutionContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            await resolveUser()
        }
        .onDisappear {
            MyTubeTopShelfCache.updateUserId(nil)
        }
        .alert("MyTube", isPresented: Binding(
            get: { topShelfError != nil },
            set: { if !$0 { topShelfError = nil } }
        )) {
            Button("OK", role: .cancel) {
                topShelfError = nil
            }
        } message: {
            Text(topShelfError ?? "")
        }
    }
}
