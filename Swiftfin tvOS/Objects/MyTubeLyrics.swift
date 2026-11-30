//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation

struct MyTubeLyricLine: Identifiable, Hashable, Sendable {

    let id: Int
    let time: Double
    let text: String
}

enum MyTubeLyrics: Sendable {

    /// Lines with timestamps, shown in step with the song.
    case synced([MyTubeLyricLine])
    case plain(String)
    case instrumental
}

/// Looks lyrics up on LRCLIB, the same source the web app uses.
@MainActor
final class MyTubeLyricsLoader {

    static let shared = MyTubeLyricsLoader()

    private struct Item: Decodable {

        let duration: Double?
        let instrumental: Bool?
        let syncedLyrics: String?
        let plainLyrics: String?
    }

    private let baseURL = URL(string: "https://lrclib.net/api")!
    private let session: URLSession

    /// Key: artist|title|duration. A nil value means nothing was found.
    private var cache: [String: MyTubeLyrics?] = [:]

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.httpAdditionalHeaders = ["User-Agent": "MyTube-tvOS"]
        session = URLSession(configuration: config)
    }

    func lyrics(for track: MyTubeMusicTrack) async throws -> MyTubeLyrics? {
        let duration = Int(track.duration.rounded())
        let key = "\(track.artist ?? "")|\(track.title)|\(duration)"
        if let cached = cache[key] { return cached }

        let result = try await fetch(track, duration: duration)
        if cache.count >= 100 { cache.removeAll() }
        cache[key] = .some(result)
        return result
    }

    private func fetch(_ track: MyTubeMusicTrack, duration: Int) async throws -> MyTubeLyrics? {
        // An exact match first: LRCLIB needs the duration to pick the right version of a song.
        if let artist = track.artist, duration > 0 {
            let items = [
                URLQueryItem(name: "track_name", value: track.title),
                URLQueryItem(name: "artist_name", value: artist),
                URLQueryItem(name: "duration", value: String(duration))
            ]

            if let data = try await get("get", items: items),
               let item = try? JSONDecoder().decode(Item.self, from: data),
               let picked = Self.pick(item) {
                return picked
            }
        }

        var items = [URLQueryItem(name: "track_name", value: track.title)]
        if let artist = track.artist {
            items.append(URLQueryItem(name: "artist_name", value: artist))
        }

        guard let data = try await get("search", items: items),
              let results = try? JSONDecoder().decode([Item].self, from: data) else { return nil }

        let candidates = duration > 0
            ? results.filter { abs(($0.duration ?? 0) - Double(duration)) <= 3 }
            : results
        return candidates.lazy.compactMap { Self.pick($0) }.first
    }

    /// Returns nil for a plain "not found" so the caller can try the next lookup.
    private func get(_ path: String, items: [URLQueryItem]) async throws -> Data? {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        components?.queryItems = items
        guard let url = components?.url else { return nil }

        let (data, response) = try await session.data(from: url)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { return nil }

        if status == 404 { return nil }
        guard 200 ..< 300 ~= status else { throw MyTubeError.serverError(status, "Lyrics service unavailable") }
        return data
    }

    private static func pick(_ item: Item) -> MyTubeLyrics? {
        if item.instrumental == true { return .instrumental }

        if let synced = item.syncedLyrics {
            let lines = parseLRC(synced)
            if !lines.isEmpty { return .synced(lines) }
        }

        if let plain = item.plainLyrics, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .plain(plain)
        }
        return nil
    }

    /// Reads `[mm:ss.xx] text` lines. A line with several timestamps is repeated for each of them.
    static func parseLRC(_ text: String) -> [MyTubeLyricLine] {
        guard let pattern = try? NSRegularExpression(pattern: #"\[(\d+):(\d{1,2}(?:\.\d+)?)\]"#) else { return [] }

        var entries: [(time: Double, text: String)] = []

        for raw in text.components(separatedBy: .newlines) {
            let line = raw as NSString
            let matches = pattern.matches(in: raw, range: NSRange(location: 0, length: line.length))
            guard let last = matches.last else { continue }

            let content = line
                .substring(from: last.range.location + last.range.length)
                .trimmingCharacters(in: .whitespaces)

            for match in matches {
                guard let minutes = Double(line.substring(with: match.range(at: 1))),
                      let seconds = Double(line.substring(with: match.range(at: 2))) else { continue }
                entries.append((minutes * 60 + seconds, content))
            }
        }

        return entries
            .sorted { $0.time < $1.time }
            .enumerated()
            .map { MyTubeLyricLine(id: $0.offset, time: $0.element.time, text: $0.element.text) }
    }
}
