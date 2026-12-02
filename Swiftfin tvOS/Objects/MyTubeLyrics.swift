//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation

/// A translated text: the song title or one lyric line. Pinyin is present only for Chinese lyrics.
struct MyTubeTranslatedText: Decodable, Hashable, Sendable {

    let vi: String
    let pinyin: String?
}

/// The server's translation of the title and each line. `lines` follow the lyrics' order.
struct MyTubeLyricsTranslation: Decodable, Hashable, Sendable {

    let required: Bool
    let mode: String
    let title: MyTubeTranslatedText?
    let lines: [MyTubeTranslatedText]

    /// False when the lyrics are already Vietnamese, so there is no translation to switch to.
    var isAvailable: Bool { required && !lines.isEmpty }
}

struct MyTubeLyricLine: Identifiable, Hashable, Sendable {

    let id: Int
    let time: Double
    let text: String
    var translation: MyTubeTranslatedText? = nil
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

    /// `ai` when the server generated the lyrics, `lrclib` for LRCLIB lyrics, and nil when the server has none.
    let source: String?
    let lyrics: Payload?
    let translation: MyTubeLyricsTranslation?

    /// Nil when the server has no lyrics for the track.
    var value: MyTubeLyrics? {
        guard let payload = lyrics else { return nil }

        if payload.instrumental == true { return .instrumental }

        if let lines = payload.lines, !lines.isEmpty {
            // Pair each translated line with its original before sorting by time, since the server's order may differ.
            var translated: [MyTubeTranslatedText]?
            if let translation, translation.isAvailable, translation.lines.count == lines.count {
                translated = translation.lines
            }
            let ordered = lines.enumerated().sorted { $0.element.time < $1.element.time }
            return .synced(ordered.enumerated().map { index, entry in
                MyTubeLyricLine(id: index, time: entry.element.time, text: entry.element.text, translation: translated?[entry.offset])
            })
        }

        if let plain = payload.plain?.trimmingCharacters(in: .whitespacesAndNewlines), !plain.isEmpty {
            return .plain(plain)
        }
        return nil
    }

    /// Nil when the server has no lyrics for the track.
    var result: MyTubeLyricsResult? {
        guard let lyricsValue = value else { return nil }
        return MyTubeLyricsResult(lyrics: lyricsValue, canRegenerate: source == "ai" || source == "lrclib", translation: translation)
    }
}

/// Lyrics from a lookup or generation, with where they came from and the translation saved with them.
struct MyTubeLyricsResult: Sendable {

    let lyrics: MyTubeLyrics
    /// Regenerate works for AI lyrics and LRCLIB lyrics, since LRCLIB timing can drift.
    let canRegenerate: Bool
    let translation: MyTubeLyricsTranslation?
}
