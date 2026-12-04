//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation

// MARK: - YouTube Cards

/// Video card returned by YouTube search, channel, and playlist endpoints.
struct MyTubeYouTubeCard: Identifiable, Hashable, Decodable, Sendable {

    let id: String
    let title: String
    let duration: Double
    let channelName: String?
    let channelId: String?
    let thumbnailUrl: String?
    let ageText: String?
    let viewCount: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case duration
        case channel
        case channelId = "channel_id"
        case thumbnail
        case ageText = "age_text"
        case viewCount = "views"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = (try? container.decode(String.self, forKey: .title)) ?? "Untitled"
        duration = (try? container.decode(Double.self, forKey: .duration)) ?? 0
        channelName = try? container.decodeIfPresent(String.self, forKey: .channel)
        channelId = try? container.decodeIfPresent(String.self, forKey: .channelId)
        thumbnailUrl = try? container.decodeIfPresent(String.self, forKey: .thumbnail)
        ageText = try? container.decodeIfPresent(String.self, forKey: .ageText)
        viewCount = try? container.decodeIfPresent(Int.self, forKey: .viewCount)
    }

    /// Converts the card to the shared video model. An empty `jellyfinItemId` marks a YouTube item.
    var asVideo: MyTubeVideo {
        var video = MyTubeVideo(
            videoId: id,
            channelId: channelId,
            channelName: channelName,
            title: title,
            descriptionText: nil,
            uploadDate: nil,
            duration: duration,
            thumbnailUrl: thumbnailUrl,
            jellyfinItemId: "",
            watched: false,
            watchedAt: nil,
            playbackPosition: 0,
            channelThumbnailUrl: nil,
            mediaType: "youtube"
        )
        video.viewCount = viewCount
        video.ageText = ageText
        return video
    }
}

struct MyTubeYouTubeVideoPage: Decodable, Sendable {

    let videos: [MyTubeYouTubeCard]
    let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case videos
        case hasMore = "has_more"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        videos = (try? container.decode([MyTubeYouTubeCard].self, forKey: .videos)) ?? []
        hasMore = (try? container.decode(Bool.self, forKey: .hasMore)) ?? false
    }
}

/// Channel or playlist listing. The server nests header metadata under `channel` or `playlist`.
struct MyTubeYouTubeListingPage: Decodable, Sendable {

    let title: String
    let channelName: String?
    let videos: [MyTubeYouTubeCard]
    let hasMore: Bool

    private struct Header: Decodable {
        let name: String?
        let title: String?
        let channel: String?
    }

    enum CodingKeys: String, CodingKey {
        case channel
        case playlist
        case videos
        case hasMore = "has_more"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let channelHeader = try? container.decodeIfPresent(Header.self, forKey: .channel)
        let playlistHeader = try? container.decodeIfPresent(Header.self, forKey: .playlist)
        title = playlistHeader?.title ?? channelHeader?.name ?? "YouTube"
        channelName = playlistHeader?.channel ?? channelHeader?.name
        videos = (try? container.decode([MyTubeYouTubeCard].self, forKey: .videos)) ?? []
        hasMore = (try? container.decode(Bool.self, forKey: .hasMore)) ?? false
    }
}

// MARK: - YouTube Search Results

struct MyTubeYouTubeChannelResult: Identifiable, Hashable, Decodable, Sendable {

    let id: String
    let name: String
    let thumbnailUrl: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case thumbnailUrl = "thumbnail"
    }
}

struct MyTubeYouTubePlaylistResult: Identifiable, Hashable, Decodable, Sendable {

    let id: String
    let title: String
    let channelName: String?
    let channelId: String?
    let videoCount: Int
    let thumbnailUrl: String?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case channelName = "channel"
        case channelId = "channel_id"
        case videoCount = "video_count"
        case thumbnailUrl = "thumbnail"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = (try? container.decode(String.self, forKey: .title)) ?? "Untitled Playlist"
        channelName = try? container.decodeIfPresent(String.self, forKey: .channelName)
        channelId = try? container.decodeIfPresent(String.self, forKey: .channelId)
        videoCount = (try? container.decode(Int.self, forKey: .videoCount)) ?? 0
        thumbnailUrl = try? container.decodeIfPresent(String.self, forKey: .thumbnailUrl)
    }
}

struct MyTubeYouTubeChannelsResponse: Decodable, Sendable {

    let channels: [MyTubeYouTubeChannelResult]
}

struct MyTubeYouTubePlaylistsResponse: Decodable, Sendable {

    let playlists: [MyTubeYouTubePlaylistResult]
}

// MARK: - Subscriptions

struct MyTubeYouTubeSubscription: Hashable, Decodable, Sendable {

    let kind: String
    let sourceId: String
    let title: String?
    let thumbnailUrl: String?
    let channelName: String?

    enum CodingKeys: String, CodingKey {
        case kind
        case sourceId = "source_id"
        case title
        case thumbnailUrl = "thumbnail_url"
        case channelName = "channel_name"
    }
}

// MARK: - Playback

struct MyTubeYouTubePlayback: Decodable, Sendable {

    let title: String
    let description: String?
    let channelId: String?
    let channelName: String?
    let playbackPosition: Double
    let watched: Bool
    let hlsUrl: String?
    let hlsIosUrl: String?
    let currentQuality: String
    let qualities: [MyTubeYouTubeQuality]
    let selectedAudioIndex: String?
    let audioTracks: [MyTubeYouTubeAudioTrack]
    let subtitles: [MyTubeYouTubeSubtitle]

    enum CodingKeys: String, CodingKey {
        case title
        case description
        case channelId = "channel_id"
        case channelName = "channel_name"
        case playbackPosition = "playback_position"
        case watched
        case hlsUrl = "hls_url"
        case hlsIosUrl = "hls_ios_url"
        case currentQuality = "current_quality"
        case qualities
        case selectedAudioIndex = "selected_audio_index"
        case audioTracks = "audio_tracks"
        case subtitles
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = (try? container.decode(String.self, forKey: .title)) ?? "Untitled"
        description = try? container.decodeIfPresent(String.self, forKey: .description)
        channelId = try? container.decodeIfPresent(String.self, forKey: .channelId)
        channelName = try? container.decodeIfPresent(String.self, forKey: .channelName)
        playbackPosition = (try? container.decode(Double.self, forKey: .playbackPosition)) ?? 0
        watched = (try? container.decode(Bool.self, forKey: .watched)) ?? false
        hlsUrl = try? container.decodeIfPresent(String.self, forKey: .hlsUrl)
        hlsIosUrl = try? container.decodeIfPresent(String.self, forKey: .hlsIosUrl)
        currentQuality = (try? container.decode(String.self, forKey: .currentQuality)) ?? "auto"
        qualities = (try? container.decode([MyTubeYouTubeQuality].self, forKey: .qualities)) ?? []
        selectedAudioIndex = container.flexibleString(forKey: .selectedAudioIndex)
        audioTracks = (try? container.decode([MyTubeYouTubeAudioTrack].self, forKey: .audioTracks)) ?? []
        subtitles = (try? container.decode([MyTubeYouTubeSubtitle].self, forKey: .subtitles)) ?? []
    }
}

struct MyTubeYouTubeQuality: Identifiable, Hashable, Decodable, Sendable {

    let id: String
    let label: String
    let isActive: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case isActive = "is_active"
    }
}

struct MyTubeYouTubeAudioTrack: Identifiable, Hashable, Sendable {

    /// YouTube tracks use a format id string, while Jellyfin tracks use an integer. Both are sent back as strings.
    let index: String
    let language: String?
    let title: String?
    let isDefault: Bool

    var id: String { index }
}

extension MyTubeYouTubeAudioTrack: Decodable {

    enum CodingKeys: String, CodingKey {
        case index
        case language
        case title
        case isDefault = "is_default"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = container.flexibleString(forKey: .index) ?? ""
        language = try? container.decodeIfPresent(String.self, forKey: .language)
        title = try? container.decodeIfPresent(String.self, forKey: .title)
        isDefault = (try? container.decode(Bool.self, forKey: .isDefault)) ?? false
    }
}

struct MyTubeYouTubeSubtitle: Identifiable, Hashable, Sendable {

    let index: String
    let language: String?
    let title: String?
    /// Relative to the server root, as returned by the backend.
    let url: String?
    let isDefault: Bool

    var id: String { index }
}

extension MyTubeYouTubeSubtitle: Decodable {

    enum CodingKeys: String, CodingKey {
        case index
        case language
        case title
        case url
        case isDefault = "is_default"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = container.flexibleString(forKey: .index) ?? ""
        language = try? container.decodeIfPresent(String.self, forKey: .language)
        title = try? container.decodeIfPresent(String.self, forKey: .title)
        url = try? container.decodeIfPresent(String.self, forKey: .url)
        isDefault = (try? container.decode(Bool.self, forKey: .isDefault)) ?? false
    }
}

private extension KeyedDecodingContainer {

    func flexibleString(forKey key: Key) -> String? {
        if let value = try? decodeIfPresent(String.self, forKey: key) {
            return value
        }
        if let value = try? decodeIfPresent(Int.self, forKey: key) {
            return String(value)
        }
        return nil
    }
}

// MARK: - Music

struct MyTubeMusicTrack: Identifiable, Hashable, Decodable, Sendable {

    let id: String
    let title: String
    let artist: String?
    let imageUrl: String?
    let duration: Double
    var favorite: Bool
    let streamUrl: String?
    /// Set only for tracks read from a playlist; needed to remove that entry.
    let playlistItemId: Int?

    /// Radio songs are YouTube videos that must be saved to the library before they play.
    var needsImport = false

    enum CodingKeys: String, CodingKey {
        case id = "track_id"
        case title
        case artist
        case imageUrl = "image_url"
        case duration
        case favorite
        case streamUrl = "stream_url"
        case playlistItemId = "item_id"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = (try? container.decode(String.self, forKey: .title)) ?? "Untitled"
        artist = try? container.decodeIfPresent(String.self, forKey: .artist)
        imageUrl = try? container.decodeIfPresent(String.self, forKey: .imageUrl)
        duration = (try? container.decode(Double.self, forKey: .duration)) ?? 0
        favorite = (try? container.decode(Bool.self, forKey: .favorite)) ?? false
        streamUrl = try? container.decodeIfPresent(String.self, forKey: .streamUrl)
        playlistItemId = try? container.decodeIfPresent(Int.self, forKey: .playlistItemId)
    }
}

struct MyTubeMusicTracksResponse: Decodable, Sendable {

    let tracks: [MyTubeMusicTrack]
}

struct MyTubeMusicRadioResponse: Decodable, Sendable {

    let videos: [MyTubeYouTubeCard]
}

extension MyTubeMusicTrack {

    init(radioCard card: MyTubeYouTubeCard) {
        id = card.id
        title = card.title
        artist = card.channelName
        imageUrl = card.thumbnailUrl
        duration = card.duration
        favorite = false
        streamUrl = "/api/yt/hls/\(card.id)/audio.m3u8"
        playlistItemId = nil
        needsImport = true
    }
}

/// Only the part of `music/home` the tvOS app uses.
struct MyTubeMusicHomeResponse: Decodable, Sendable {

    let recentlyPlayed: [MyTubeMusicTrack]

    enum CodingKeys: String, CodingKey {
        case recentlyPlayed = "recently_played"
    }
}

/// An artist or collection group, as listed by `music/artists` and `music/collections`.
struct MyTubeMusicGroup: Identifiable, Hashable, Decodable, Sendable {

    let name: String
    let trackCount: Int
    let imageUrl: String?

    var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name
        case trackCount = "track_count"
        case imageUrl = "image_url"
    }
}

struct MyTubeMusicArtistsResponse: Decodable, Sendable {

    let artists: [MyTubeMusicGroup]
}

struct MyTubeMusicCollectionsResponse: Decodable, Sendable {

    let collections: [MyTubeMusicGroup]
}

struct MyTubeMusicPlaylist: Identifiable, Hashable, Decodable, Sendable {

    let id: String
    let name: String
    let trackCount: Int
    let imageUrl: String?
    /// Present only on the detail response.
    let tracks: [MyTubeMusicTrack]?

    enum CodingKeys: String, CodingKey {
        case id = "playlist_id"
        case name
        case trackCount = "track_count"
        case imageUrl = "image_url"
        case tracks
    }
}

struct MyTubeMusicPlaylistsResponse: Decodable, Sendable {

    let playlists: [MyTubeMusicPlaylist]
}

/// Tabs for the YouTube "Continue Watching" shelf; raw values match the backend `mode` query parameter.
enum MyTubeContinueMode: String, CaseIterable, Identifiable, Sendable {

    case inProgress = "in_progress"
    case recent

    var id: String { rawValue }

    var title: String {
        switch self {
        case .inProgress: "Continue Watching"
        case .recent: "Recently Watched"
        }
    }
}
