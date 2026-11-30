//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

extension NavigationRoute {

    static func myTubeYouTubeListing(source: MyTubeYouTubeSource) -> NavigationRoute {
        let id: String
        switch source {
        case let .channel(channel):
            id = "myTubeYouTubeChannel-\(channel.id)"
        case let .playlist(playlist):
            id = "myTubeYouTubePlaylist-\(playlist.id)"
        }

        return NavigationRoute(id: id) {
            MyTubeYouTubeListingView(source: source)
        }
    }

    static func myTubeShowDetail(show: MyTubeShow) -> NavigationRoute {
        NavigationRoute(id: "myTubeShowDetail-\(show.showId)") {
            MyTubeShowDetailView(show: show)
        }
    }

    static func myTubeMovieDetail(movie: MyTubeMovie, relatedMovies: [MyTubeMovie]) -> NavigationRoute {
        NavigationRoute(id: "myTubeMovieDetail-\(movie.movieId)") {
            MyTubeMovieDetailView(movie: movie, relatedMovies: relatedMovies)
        }
    }

    static func myTubeMusicDetail(source: MyTubeMusicSource) -> NavigationRoute {
        NavigationRoute(id: source.routeId) {
            MyTubeMusicDetailView(source: source)
        }
    }
}
