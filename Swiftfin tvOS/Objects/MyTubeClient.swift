//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import FactoryKit
import Foundation

enum MyTubeError: LocalizedError {

    case noActiveServer
    case noActiveUser
    case userNotResolved
    case invalidURL
    case serverError(Int, String)

    var errorDescription: String? {
        switch self {
        case .noActiveServer:
            return "No active Jellyfin server connection found"
        case .noActiveUser:
            return "No active Swiftfin user found"
        case .userNotResolved:
            return "MyTube user is still loading"
        case .invalidURL:
            return "Invalid MyTube server URL"
        case let .serverError(code, message):
            return "MyTube server error (\(code)): \(message)"
        }
    }
}

@MainActor
final class MyTubeClient {

    static let shared = MyTubeClient()

    private let session: URLSession

    /// AI lyrics generation takes minutes, which is longer than the resource timeout of `session`.
    private let longSession: URLSession

    private(set) var userId: String?

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        self.session = URLSession(configuration: config)

        let longConfig = URLSessionConfiguration.default
        longConfig.timeoutIntervalForRequest = 900
        longConfig.timeoutIntervalForResource = 900
        self.longSession = URLSession(configuration: longConfig)
    }

    // MARK: - User

    /// Resolves the MyTube user for the logged-in Swiftfin user and stores its id for scoped requests.
    func resolveCurrentUser() async throws -> String {
        userId = nil

        guard let username = Container.shared.currentUserSession()?.user.username, !username.isEmpty else {
            throw MyTubeError.noActiveUser
        }

        let base = try baseURL()
        var request = URLRequest(url: base.appendingPathComponent("users").appendingPathComponent("ensure"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["name": username])

        let data = try await execute(request)
        let user = try JSONDecoder().decode(MyTubeUser.self, from: data)
        userId = user.userId
        return user.userId
    }

    private func baseURL() throws -> URL {
        try serverRoot().appendingPathComponent("api")
    }

    /// Server origin without the `/api` suffix. Relative URLs returned by the backend resolve against this.
    func serverRoot() throws -> URL {
        guard let userSession = Container.shared.currentUserSession(),
              let host = userSession.server.effectiveServerURL.host else {
            throw MyTubeError.noActiveServer
        }

        // Port 8000 is default for MyTube backend on the same server as Jellyfin
        guard let url = URL(string: "http://\(host):8000") else {
            throw MyTubeError.invalidURL
        }

        return url
    }

    /// Resolves a backend URL, which may be relative (`/api/...`) or absolute.
    func resolve(_ path: String?) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        guard let root = try? serverRoot() else { return nil }
        return URL(string: path, relativeTo: root)?.absoluteURL
    }

    // MARK: - GET Requests

    func getContinueWatching(mode: MyTubeContinueMode = .inProgress) async throws -> MyTubeFeedResponse {
        let base = try baseURL()
        var components = URLComponents(
            url: base.appendingPathComponent("home").appendingPathComponent("continue-watching"),
            resolvingAgainstBaseURL: true
        )
        components?.queryItems = [URLQueryItem(name: "mode", value: mode.rawValue)]

        guard let url = components?.url else { throw MyTubeError.invalidURL }
        return try await fetch(url)
    }

    func getHomeFeed(
        unplayedOnly: Bool = true,
        limit: Int = 50,
        offset: Int = 0
    ) async throws -> MyTubeFeedResponse {
        let base = try baseURL()
        var components = URLComponents(url: base.appendingPathComponent("home"), resolvingAgainstBaseURL: true)
        components?.queryItems = [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "unplayed_only", value: unplayedOnly ? "true" : "false")
        ]

        guard let url = components?.url else { throw MyTubeError.invalidURL }
        return try await fetch(url)
    }

    // MARK: - YouTube

    func searchVideos(query: String, offset: Int = 0, limit: Int = 20) async throws -> MyTubeYouTubeVideoPage {
        try await fetchQuery(
            "yt/search",
            items: [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "offset", value: String(offset)),
                URLQueryItem(name: "limit", value: String(limit))
            ]
        )
    }

    func searchChannels(query: String) async throws -> [MyTubeYouTubeChannelResult] {
        let response: MyTubeYouTubeChannelsResponse = try await fetchQuery(
            "yt/search/channels",
            items: [URLQueryItem(name: "q", value: query)]
        )
        return response.channels
    }

    func searchPlaylists(query: String) async throws -> [MyTubeYouTubePlaylistResult] {
        let response: MyTubeYouTubePlaylistsResponse = try await fetchQuery(
            "yt/search/playlists",
            items: [URLQueryItem(name: "q", value: query)]
        )
        return response.playlists
    }

    func getChannelVideos(channelId: String, offset: Int = 0, limit: Int = 30) async throws -> MyTubeYouTubeListingPage {
        try await fetchQuery(
            "yt/channel",
            items: [
                URLQueryItem(name: "ref", value: channelId),
                URLQueryItem(name: "offset", value: String(offset)),
                URLQueryItem(name: "limit", value: String(limit))
            ]
        )
    }

    func getChannelPlaylists(channelId: String) async throws -> [MyTubeYouTubePlaylistResult] {
        let response: MyTubeYouTubePlaylistsResponse = try await fetchQuery(
            "yt/channel/playlists",
            items: [URLQueryItem(name: "ref", value: channelId)]
        )
        return response.playlists
    }

    func getPlaylistVideos(playlistId: String, offset: Int = 0, limit: Int = 50) async throws -> MyTubeYouTubeListingPage {
        let base = try baseURL()
        let url = base.appendingPathComponent("yt").appendingPathComponent("playlist").appendingPathComponent(playlistId)
        return try await fetchQuery(
            url,
            items: [
                URLQueryItem(name: "offset", value: String(offset)),
                URLQueryItem(name: "limit", value: String(limit))
            ]
        )
    }

    func getSubscriptions() async throws -> [MyTubeYouTubeSubscription] {
        let base = try baseURL()
        let url = base.appendingPathComponent("yt").appendingPathComponent("subscriptions")
        return try await fetch(url)
    }

    func subscribe(kind: String, sourceId: String, title: String, thumbnailUrl: String?, channelName: String?) async throws {
        let base = try baseURL()
        let url = base.appendingPathComponent("yt").appendingPathComponent("subscriptions")
        var request = try scopedRequest(url, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        var payload: [String: Any] = [
            "kind": kind,
            "source_id": sourceId,
            "title": title
        ]
        if let thumbnailUrl { payload["thumbnail_url"] = thumbnailUrl }
        if let channelName { payload["channel_name"] = channelName }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        _ = try await execute(request)
    }

    func unsubscribe(kind: String, sourceId: String) async throws {
        let base = try baseURL()
        let url = base.appendingPathComponent("yt")
            .appendingPathComponent("subscriptions")
            .appendingPathComponent(kind)
            .appendingPathComponent(sourceId)
        let request = try scopedRequest(url, method: "DELETE")
        _ = try await execute(request)
    }

    /// Playback details for a YouTube video. `quality` is `auto` or `NNNp`; `audioStreamIndex` is a format id from `audio_tracks`.
    func getPlayback(
        videoId: String,
        quality: String? = nil,
        audioStreamIndex: String? = nil
    ) async throws -> MyTubeYouTubePlayback {
        let base = try baseURL()
        let url = base.appendingPathComponent("videos").appendingPathComponent(videoId).appendingPathComponent("playback")

        var items = [URLQueryItem(name: "mode", value: "video")]
        if let quality { items.append(URLQueryItem(name: "quality", value: quality)) }
        if let audioStreamIndex { items.append(URLQueryItem(name: "audio_stream_index", value: audioStreamIndex)) }
        return try await fetchQuery(url, items: items)
    }

    // MARK: - Music

    func getMusicTracks(query: String = "") async throws -> [MyTubeMusicTrack] {
        let response: MyTubeMusicTracksResponse = try await fetchQuery(
            "music/tracks",
            items: [URLQueryItem(name: "q", value: query)]
        )
        return response.tracks
    }

    func setMusicFavorite(trackId: String, favorite: Bool) async throws {
        let base = try baseURL()
        let url = base.appendingPathComponent("music").appendingPathComponent("tracks").appendingPathComponent(trackId).appendingPathComponent("favorite")
        var request = try scopedRequest(url, method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["favorite": favorite])
        _ = try await execute(request)
    }

    /// Saved lyrics or LRCLIB, as checked by the server. Nil when neither has them.
    func getMusicLyrics(trackId: String) async throws -> MyTubeLyricsResult? {
        let base = try baseURL()
        let url = base.appendingPathComponent("music").appendingPathComponent("tracks").appendingPathComponent(trackId).appendingPathComponent("lyrics")
        let response: MyTubeLyricsResponse = try await fetch(url)
        return response.result
    }

    /// Transcribes the track with AI on the server, which saves the result for everyone.
    /// `regenerate` replaces the saved lyrics. If generation fails, the server keeps the previous lyrics.
    func generateMusicLyrics(trackId: String, regenerate: Bool = false) async throws -> MyTubeLyricsResult {
        let base = try baseURL()
        let url = base.appendingPathComponent("music").appendingPathComponent("tracks").appendingPathComponent(trackId).appendingPathComponent("lyrics").appendingPathComponent("generate")
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if regenerate {
            components?.queryItems = [URLQueryItem(name: "regenerate", value: "true")]
        }
        let request = try scopedRequest(components?.url ?? url, method: "POST")

        let data: Data
        do {
            data = try await execute(request, using: longSession)
        } catch MyTubeError.serverError(let code, let body) {
            // FastAPI sends errors as {"detail": "..."}. Show the message alone.
            throw MyTubeError.serverError(code, Self.errorDetail(body))
        }

        guard let result = try JSONDecoder().decode(MyTubeLyricsResponse.self, from: data).result else {
            throw MyTubeError.serverError(-1, "No lyrics were returned")
        }
        return result
    }

    /// Songs similar to a YouTube video, in YouTube's order. The seed video is not included.
    func getMusicRadio(videoId: String) async throws -> [MyTubeYouTubeCard] {
        let base = try baseURL()
        let url = base.appendingPathComponent("yt").appendingPathComponent("radio").appendingPathComponent(videoId)
        let response: MyTubeMusicRadioResponse = try await fetch(url)
        return response.videos
    }

    /// Videos YouTube suggests after the given video. Same `{ "videos": [...] }` shape as radio.
    func getYtRelated(videoId: String) async throws -> [MyTubeYouTubeCard] {
        let base = try baseURL()
        let url = base.appendingPathComponent("yt").appendingPathComponent("related").appendingPathComponent(videoId)
        let response: MyTubeMusicRadioResponse = try await fetch(url)
        return response.videos
    }

    /// Saves a YouTube video to the library so that lyrics and play history can refer to it.
    func importYouTubeVideo(videoId: String) async throws {
        let base = try baseURL()
        let url = base.appendingPathComponent("yt").appendingPathComponent("video").appendingPathComponent(videoId).appendingPathComponent("import")
        let request = try scopedRequest(url, method: "POST")
        _ = try await execute(request)
    }

    func recordMusicPlay(trackId: String) async throws {
        let base = try baseURL()
        let url = base.appendingPathComponent("music").appendingPathComponent("tracks").appendingPathComponent(trackId).appendingPathComponent("played")
        let request = try scopedRequest(url, method: "POST")
        _ = try await execute(request)
    }

    func getMusicArtists() async throws -> [MyTubeMusicGroup] {
        let base = try baseURL()
        let url = base.appendingPathComponent("music").appendingPathComponent("artists")
        let response: MyTubeMusicArtistsResponse = try await fetch(url)
        return response.artists
    }

    func getMusicArtistTracks(artist: String) async throws -> [MyTubeMusicTrack] {
        let base = try baseURL()
        let url = base.appendingPathComponent("music").appendingPathComponent("artists").appendingPathComponent(artist)
        let response: MyTubeMusicTracksResponse = try await fetch(url)
        return response.tracks
    }

    func getMusicCollections() async throws -> [MyTubeMusicGroup] {
        let base = try baseURL()
        let url = base.appendingPathComponent("music").appendingPathComponent("collections")
        let response: MyTubeMusicCollectionsResponse = try await fetch(url)
        return response.collections
    }

    func getMusicCollectionTracks(collection: String) async throws -> [MyTubeMusicTrack] {
        let base = try baseURL()
        let url = base.appendingPathComponent("music").appendingPathComponent("collections").appendingPathComponent(collection)
        let response: MyTubeMusicTracksResponse = try await fetch(url)
        return response.tracks
    }

    func getMusicFavorites() async throws -> [MyTubeMusicTrack] {
        let base = try baseURL()
        let url = base.appendingPathComponent("music").appendingPathComponent("favorites")
        let response: MyTubeMusicTracksResponse = try await fetch(url)
        return response.tracks
    }

    func getMusicRecentlyPlayed() async throws -> [MyTubeMusicTrack] {
        let base = try baseURL()
        let url = base.appendingPathComponent("music").appendingPathComponent("home")
        let response: MyTubeMusicHomeResponse = try await fetch(url)
        return response.recentlyPlayed
    }

    func getMusicPlaylists() async throws -> [MyTubeMusicPlaylist] {
        let base = try baseURL()
        let url = base.appendingPathComponent("music").appendingPathComponent("playlists")
        let response: MyTubeMusicPlaylistsResponse = try await fetch(url)
        return response.playlists
    }

    func getMusicPlaylist(playlistId: String) async throws -> MyTubeMusicPlaylist {
        let base = try baseURL()
        let url = base.appendingPathComponent("music").appendingPathComponent("playlists").appendingPathComponent(playlistId)
        return try await fetch(url)
    }

    func addTrackToMusicPlaylist(playlistId: String, trackId: String) async throws {
        let base = try baseURL()
        let url = base.appendingPathComponent("music").appendingPathComponent("playlists").appendingPathComponent(playlistId).appendingPathComponent("tracks")
        var request = try scopedRequest(url, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["track_id": trackId])
        _ = try await execute(request)
    }

    func removeMusicPlaylistItem(playlistId: String, itemId: Int) async throws {
        let base = try baseURL()
        let url = base.appendingPathComponent("music").appendingPathComponent("playlists").appendingPathComponent(playlistId).appendingPathComponent("items").appendingPathComponent(String(itemId))
        let request = try scopedRequest(url, method: "DELETE")
        _ = try await execute(request)
    }

    func getMoviesHome(filter: String = "all") async throws -> MyTubeMoviesHome {
        let base = try baseURL()
        let url = base.appendingPathComponent("movies").appendingPathComponent("home")
        var components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        components?.queryItems = [URLQueryItem(name: "filter_type", value: filter)]

        guard let requestURL = components?.url else { throw MyTubeError.invalidURL }
        return try await fetch(requestURL)
    }

    func getMovieDetail(movieId: String) async throws -> MyTubeMovie {
        let base = try baseURL()
        let url = base.appendingPathComponent("movies").appendingPathComponent(movieId)
        return try await fetch(url)
    }

    func getShowsHome() async throws -> MyTubeShowsHome {
        let base = try baseURL()
        let url = base.appendingPathComponent("shows").appendingPathComponent("home")
        return try await fetch(url)
    }

    func getShowDetail(showId: String) async throws -> MyTubeShowDetail {
        let base = try baseURL()
        let url = base.appendingPathComponent("shows").appendingPathComponent(showId)
        return try await fetch(url)
    }

    // MARK: - Actions (POST / DELETE)

    func reportProgress(videoId: String, position: Double, duration: Double) async {
        do {
            let base = try baseURL()
            let url = base.appendingPathComponent("videos").appendingPathComponent(videoId).appendingPathComponent("progress")

            var request = try scopedRequest(url, method: "POST")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")

            let payload: [String: Double] = [
                "position": position,
                "duration": duration
            ]
            request.httpBody = try JSONSerialization.data(withJSONObject: payload)

            _ = try await session.data(for: request)
        } catch {
            // Non-fatal progress reporting error
            print("MyTube reportProgress error: \(error.localizedDescription)")
        }
    }

    func markWatched(videoId: String) async throws {
        let base = try baseURL()
        let url = base.appendingPathComponent("videos").appendingPathComponent(videoId).appendingPathComponent("watched")
        let request = try scopedRequest(url, method: "POST")
        _ = try await execute(request)
    }

    func markUnwatched(videoId: String) async throws {
        let base = try baseURL()
        let url = base.appendingPathComponent("videos").appendingPathComponent(videoId).appendingPathComponent("unwatched")
        let request = try scopedRequest(url, method: "POST")
        _ = try await execute(request)
    }

    func triggerScan() async throws {
        let base = try baseURL()
        let url = base.appendingPathComponent("admin").appendingPathComponent("scan")
        let request = try scopedRequest(url, method: "POST")
        _ = try await execute(request)
    }

    // MARK: - Helpers

    private func scopedRequest(_ url: URL, method: String = "GET") throws -> URLRequest {
        guard let userId else { throw MyTubeError.userNotResolved }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(userId, forHTTPHeaderField: "X-MyTube-User")
        return request
    }

    private func fetch<T: Decodable>(_ url: URL) async throws -> T {
        let request = try scopedRequest(url)
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw MyTubeError.serverError(-1, "Invalid response")
        }

        guard 200 ..< 300 ~= httpResponse.statusCode else {
            let message = String(data: data, encoding: .utf8) ?? "HTTP \(httpResponse.statusCode)"
            throw MyTubeError.serverError(httpResponse.statusCode, message)
        }

        let decoder = JSONDecoder()
        return try decoder.decode(T.self, from: data)
    }

    /// Fetches `/api/<path>` with query items.
    private func fetchQuery<T: Decodable>(_ path: String, items: [URLQueryItem]) async throws -> T {
        let base = try baseURL()
        let url = path.split(separator: "/").reduce(base) { $0.appendingPathComponent(String($1)) }
        return try await fetchQuery(url, items: items)
    }

    private func fetchQuery<T: Decodable>(_ url: URL, items: [URLQueryItem]) async throws -> T {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        components?.queryItems = items

        guard let requestURL = components?.url else { throw MyTubeError.invalidURL }
        return try await fetch(requestURL)
    }

    private static func errorDetail(_ body: String) -> String {
        struct ErrorBody: Decodable {

            let detail: String
        }

        guard let data = body.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(ErrorBody.self, from: data) else { return body }
        return parsed.detail
    }

    private func execute(_ request: URLRequest, using urlSession: URLSession? = nil) async throws -> Data {
        let (data, response) = try await (urlSession ?? session).data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw MyTubeError.serverError(-1, "Invalid response")
        }

        guard 200 ..< 300 ~= httpResponse.statusCode else {
            let message = String(data: data, encoding: .utf8) ?? "HTTP \(httpResponse.statusCode)"
            throw MyTubeError.serverError(httpResponse.statusCode, message)
        }

        return data
    }
}
