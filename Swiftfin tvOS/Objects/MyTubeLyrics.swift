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

/// The `GET` and `POST .../lyrics` payload. The server checks saved lyrics and LRCLIB before it generates with AI.
struct MyTubeLyricsResponse: Decodable, Sendable {

    struct Payload: Decodable, Sendable {

        struct Line: Decodable, Sendable {

            let time: Double
            let text: String
        }

        let lines: [Line]?
        let plain: String?
        let instrumental: Bool?
    }

    let lyrics: Payload?

    /// Nil when the server has no lyrics for the track.
    var value: MyTubeLyrics? {
        guard let payload = lyrics else { return nil }

        if payload.instrumental == true { return .instrumental }

        if let lines = payload.lines, !lines.isEmpty {
            let ordered = lines.sorted { $0.time < $1.time }
            return .synced(ordered.enumerated().map { MyTubeLyricLine(id: $0.offset, time: $0.element.time, text: $0.element.text) })
        }

        if let plain = payload.plain?.trimmingCharacters(in: .whitespacesAndNewlines), !plain.isEmpty {
            return .plain(plain)
        }
        return nil
    }
}
