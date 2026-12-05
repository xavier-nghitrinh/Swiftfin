import asyncio
import json
import random
import sys
from contextlib import nullcontext
from datetime import datetime, timedelta, timezone
from pathlib import Path
from fastapi import BackgroundTasks
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from starlette.testclient import TestClient
import backend.database as database
import backend.main as main
from backend.database import get_db, init_db
from backend.main import app, report_playback_progress, ProgressPayload
from backend.playback_service import PlaybackService
from backend.movies_service import MoviesService
from backend.jellyfin_client import JellyfinClient
from backend.user_service import UserService
import backend.playback_service as playback_service
import backend.synthesis_service as synthesis_service
import backend.lyrics_service as lyrics_service
from backend.synthesis_service import vtt_to_transcript

client = TestClient(app)

def _no_progress(cursor, user_id, media_id):
    return None

def test_playback_defaults_to_original_direct(monkeypatch):
    media = {
        "video_id": "test-video",
        "jellyfin_item_id": "jellyfin-item",
        "title": "Test video",
        "channel_name": "Test channel",
        "duration": 120,
        "playback_position": 0,
        "watched": False,
    }

    class FakeConnection:
        def cursor(self):
            return object()

    monkeypatch.setattr(playback_service, "get_db", lambda: nullcontext(FakeConnection()))
    monkeypatch.setattr(playback_service, "find_media_item", lambda cursor, video_id: (media, "video"))
    monkeypatch.setattr(UserService, "get_progress", staticmethod(_no_progress))
    monkeypatch.setattr(playback_service.jellyfin, "get_item_details", lambda item_id: {})
    monkeypatch.setattr(playback_service.jellyfin, "stop_active_encodings", lambda device_id: None)
    monkeypatch.setattr(playback_service.jellyfin, "get_stream_url", lambda *args, **kwargs: "/direct")
    monkeypatch.setattr(playback_service.jellyfin, "get_hls_url", lambda *args, **kwargs: "/hls")
    monkeypatch.setattr(playback_service.jellyfin, "get_hls_ios_url", lambda *args, **kwargs: "/hls-ios")

    result = PlaybackService.get_playback_data("test-video", "user-1")

    assert result["current_quality"] == "480p"
    assert result["use_hls"] is True
    assert next(q for q in result["qualities"] if q["id"] == "480p")["is_active"] is True
    assert next(q for q in result["qualities"] if q["id"] == "480p")["label"] == "480p (675 MB/h)"

    direct = PlaybackService.get_playback_data("test-video", "user-1", quality="direct")
    assert direct["current_quality"] == "direct"
    assert direct["use_hls"] is False
    assert all(q["mb_per_hour"] is not None for q in result["qualities"] + direct["qualities"])


def test_playback_audio_only_uses_selected_audio_track(monkeypatch):
    media = {
        "video_id": "test-video",
        "jellyfin_item_id": "jellyfin-item",
        "title": "Test video",
        "channel_name": "Test channel",
        "duration": 120,
        "playback_position": 0,
        "watched": False,
    }

    class FakeConnection:
        def cursor(self):
            return object()

    monkeypatch.setattr(playback_service, "get_db", lambda: nullcontext(FakeConnection()))
    monkeypatch.setattr(playback_service, "find_media_item", lambda cursor, video_id: (media, "video"))
    monkeypatch.setattr(UserService, "get_progress", staticmethod(_no_progress))
    monkeypatch.setattr(
        playback_service.jellyfin,
        "get_item_details",
        lambda item_id: {
            "MediaStreams": [
                {"Type": "Video", "Index": 0, "Width": 1920, "Height": 1080},
                {"Type": "Audio", "Index": 1, "Language": "en", "Codec": "aac"},
                {"Type": "Audio", "Index": 2, "Language": "vi", "Codec": "aac"},
            ]
        },
    )
    monkeypatch.setattr(playback_service.jellyfin, "stop_active_encodings", lambda device_id: None)
    monkeypatch.setattr(playback_service.jellyfin, "get_stream_url", lambda *args, **kwargs: "/direct")
    monkeypatch.setattr(
        playback_service.jellyfin,
        "get_audio_only_url",
        lambda item_id, audio_index: f"/api/jellyfin/{item_id}/audio?AudioStreamIndex={audio_index}",
    )
    monkeypatch.setattr(playback_service.jellyfin, "get_hls_url", lambda *args, **kwargs: "/hls")
    monkeypatch.setattr(playback_service.jellyfin, "get_hls_ios_url", lambda *args, **kwargs: "/hls-ios")

    result = PlaybackService.get_playback_data(
        "test-video",
        "user-1",
        audio_stream_index="2",
        quality="audio_only",
    )

    assert result["current_quality"] == "audio_only"
    assert result["use_hls"] is False
    assert result["audio_only_url"] == "/api/jellyfin/jellyfin-item/audio?AudioStreamIndex=2"
    assert next(q for q in result["qualities"] if q["id"] == "audio_only")["is_active"] is True


def test_audio_proxy_resource_is_limited_to_audio_stream(monkeypatch):
    class FakeCursor:
        def execute(self, query, params):
            pass

        def fetchone(self):
            return ("exists",)

    class FakeConnection:
        def cursor(self):
            return FakeCursor()

    class FakeUpstream:
        status_code = 200
        headers = {"Content-Type": "audio/mpeg"}

        def iter_content(self, chunk_size):
            yield b"audio"

        def close(self):
            pass

    calls = []
    monkeypatch.setattr(main, "get_db", lambda: nullcontext(FakeConnection()))
    monkeypatch.setattr(
        main.jellyfin,
        "proxy_media_request",
        lambda *args: (calls.append(args) or FakeUpstream()),
    )

    response = client.get("/api/jellyfin/jellyfin-item/audio?AudioCodec=mp3")

    assert response.status_code == 200
    assert response.content == b"audio"
    assert calls == [("jellyfin-item", "audio", {"AudioCodec": "mp3"}, None)]
    assert client.get("/api/jellyfin/jellyfin-item/audio/anything").status_code == 404


def test_audio_only_url_and_proxy_target_jellyfin_audio_controller():
    class FakeSession:
        def get(self, url, **kwargs):
            self.url = url
            self.kwargs = kwargs
            return object()

    client = JellyfinClient(base_url="http://jellyfin")
    client.session = FakeSession()
    client.proxy_media_request("item-id", "audio", {"AudioCodec": "mp3"}, None)

    assert client.session.url == "http://jellyfin/Audio/item-id/stream"
    assert client.session.kwargs["params"] == {"AudioCodec": "mp3"}


def test_progress_jellyfin_sync_is_backgrounded(monkeypatch):
    sync_calls = []
    monkeypatch.setattr(
        PlaybackService,
        "update_progress",
        staticmethod(lambda video_id, user_id, position, duration: {"status": "ok", "watched": False}),
    )
    monkeypatch.setattr(
        PlaybackService,
        "sync_progress_to_jellyfin",
        staticmethod(lambda video_id, position: sync_calls.append((video_id, position))),
    )
    user = {"user_id": "user-1", "name": "Ann", "created_at": "now"}

    background_tasks = BackgroundTasks()
    result = report_playback_progress(
        "test-video",
        ProgressPayload(position=12, duration=100),
        background_tasks,
        user,
    )
    assert result["status"] == "ok"
    assert background_tasks.tasks == []
    assert sync_calls == []

    background_tasks = BackgroundTasks()
    report_playback_progress(
        "test-video",
        ProgressPayload(position=17, duration=100, sync_to_jellyfin=True),
        background_tasks,
        user,
    )
    assert sync_calls == []
    assert len(background_tasks.tasks) == 1
    asyncio.run(background_tasks())
    assert sync_calls == [("test-video", 17)]


@pytest.fixture
def temp_db(tmp_path, monkeypatch):
    monkeypatch.setattr(database, "DB_PATH", str(tmp_path / "mytube.db"))
    init_db()
    return tmp_path

def _create_user(name):
    resp = client.post("/api/users", json={"name": name})
    assert resp.status_code == 201, resp.text
    return {"X-MyTube-User": resp.json()["user_id"]}

def test_user_header_is_required_and_must_match_a_user(temp_db):
    resp = client.get("/api/home")
    assert resp.status_code == 400
    assert resp.json() == {"detail": "X-MyTube-User header required"}

    resp = client.get("/api/home", headers={"X-MyTube-User": "no-such-user"})
    assert resp.status_code == 404
    assert resp.json() == {"detail": "User not found"}

YT_ALPHA = "UC" + "a" * 22
YT_BETA = "UC" + "b" * 22

def _seed_yt_video(video_id, channel_id, upload_date="2024-01-01", duration=600, title=None, view_count=0):
    with get_db() as conn:
        conn.execute(
            "INSERT OR IGNORE INTO yt_channels (channel_id, name, url, thumbnail_url, last_synced_at, created_at) VALUES (?, 'Yt channel', '', '', '', '2024-01-01T00:00:00+00:00')",
            (channel_id,),
        )
        conn.execute(
            """INSERT INTO yt_videos (video_id, channel_id, channel_name, title, description, upload_date, duration, thumbnail_url, view_count, last_seen_at, created_at)
               VALUES (?, ?, 'Yt channel', ?, '', ?, ?, '', ?, '', '2024-01-01T00:00:00+00:00')""",
            (video_id, channel_id, title or f"Yt {video_id}", upload_date, duration, view_count),
        )
        conn.commit()

def test_home_feed_only_lists_subscribed_yt_channels(temp_db):
    _seed_yt_video("a1", YT_ALPHA)
    _seed_yt_video("b1", YT_BETA)
    headers = _create_user("Ann")

    assert client.get("/api/home", headers=headers).json()["items"] == []

    resp = client.post("/api/yt/subscriptions", json={"kind": "channel", "source_id": YT_ALPHA}, headers=headers)
    assert resp.status_code == 201, resp.text
    items = client.get("/api/home", headers=headers).json()["items"]
    assert [item["video_id"] for item in items] == ["a1"]

def test_newest_first_puts_unknown_ages_last():
    from backend.youtube import live

    cards = [{"id": "old", "age": None}, {"id": "day", "age": 86400}, {"id": "hour", "age": 3600}]
    assert [c["id"] for c in live._newest_first(cards)] == ["hour", "day", "old"]


def test_radio_drops_the_seed_and_duplicate_entries(monkeypatch):
    from backend.youtube import live

    seed = "dQw4w9WgXcQ"
    entries = [{"id": seed}, {"id": "AAAAAAAAAAA", "title": "A"}, {"id": "AAAAAAAAAAA", "title": "A"}, {"id": "BBBBBBBBBBB"}]
    monkeypatch.setattr(live, "_extract", lambda url, **kwargs: {"entries": entries})
    assert [v["id"] for v in live.radio(seed)["videos"]] == ["AAAAAAAAAAA", "BBBBBBBBBBB"]


def test_extract_words_reads_word_timings_and_skips_other_annotations():
    response = {
        "outputs": [{"content": [
            {"type": "word_info", "text": "ơi", "start_offset": "12.45s", "end_offset": "12.8s"},
            {"type": "word_info", "text": "Em", "start_offset": "12.1s", "end_offset": "12.4s"},
            {"type": "speaker_info", "text": "x", "start_offset": "0s", "end_offset": "1s"},
            {"type": "word_info", "text": "", "start_offset": "13s", "end_offset": "13.1s"},
        ]}]
    }
    assert lyrics_service.extract_words(response) == [
        {"text": "Em", "start": 12.1, "end": 12.4},
        {"text": "ơi", "start": 12.45, "end": 12.8},
    ]

def test_group_words_breaks_lines_at_sentence_punctuation_and_long_pauses():
    words = [
        {"text": "Em", "start": 12.1, "end": 12.4},
        {"text": "ơi.", "start": 12.45, "end": 12.8},
        {"text": "Hà", "start": 13.0, "end": 13.3},
        {"text": "ở", "start": 13.35, "end": 13.5},
        {"text": "đây", "start": 13.55, "end": 13.9},
        {"text": "Tôi", "start": 15.6, "end": 15.9},
        {"text": "hát", "start": 15.95, "end": 16.2},
        {"text": "một", "start": 16.25, "end": 16.5},
    ]
    assert lyrics_service.group_words(words) == [
        {"time": 12.1, "text": "Em ơi."},
        {"time": 13.0, "text": "Hà ở đây"},
        {"time": 15.6, "text": "Tôi hát một"},
    ]

def test_group_words_folds_short_pause_fragment_into_previous_line():
    words = [
        {"text": "Hà", "start": 13.0, "end": 13.3},
        {"text": "ở", "start": 13.35, "end": 13.5},
        {"text": "đây", "start": 13.55, "end": 13.9},
        {"text": "Tôi", "start": 15.6, "end": 15.9},
        {"text": "hát", "start": 16.0, "end": 16.3},
    ]
    assert lyrics_service.group_words(words) == [{"time": 13.0, "text": "Hà ở đây Tôi hát"}]

def test_group_words_splits_long_sentence_at_clause_break_or_near_middle():
    with_comma = [{"text": f"w{i}," if i == 6 else f"w{i}", "start": i * 0.2, "end": i * 0.2 + 0.1} for i in range(14)]
    lines = lyrics_service.group_words(with_comma)
    assert [len(line["text"].split()) for line in lines] == [7, 7]
    assert lines[1]["text"].startswith("w7")

    plain = [{"text": f"w{i}", "start": i * 0.2, "end": i * 0.2 + 0.1} for i in range(13)]
    assert [len(line["text"].split()) for line in lyrics_service.group_words(plain)] == [6, 7]

SEGMENT_WORDS = [
    {"text": "Em", "start": 12.1, "end": 12.4},
    {"text": "ơi", "start": 12.45, "end": 12.8},
    {"text": "hát", "start": 13.0, "end": 13.2},
    {"text": "một", "start": 13.3, "end": 13.5},
    {"text": "bài", "start": 13.6, "end": 13.9},
    {"text": "ca", "start": 15.0, "end": 15.2},
    {"text": "dài", "start": 15.3, "end": 15.6},
]

def test_segment_lines_uses_word_start_times_and_keeps_unanchored_sections(monkeypatch):
    raw = '{"lines": [{"i": 0, "text": "Em ơi, hát một bài."}, {"i": 5, "text": "Ca dài."}, {"i": null, "time": 1.0, "text": "Đoạn đầu"}]}'
    monkeypatch.setattr(lyrics_service, "_generate", lambda payload: raw)
    assert lyrics_service.segment_lines("uri", "audio/mpeg", SEGMENT_WORDS, 100) == [
        {"time": 1.0, "text": "Đoạn đầu"},
        {"time": 12.1, "text": "Em ơi, hát một bài."},
        {"time": 15.0, "text": "Ca dài."},
    ]

def test_segment_lines_accepts_chinese_lines_without_spaces(monkeypatch):
    words = [{"text": ch, "start": 10 + i * 0.4, "end": 10.3 + i * 0.4} for i, ch in enumerate("我是海童啊走在你的眼眸")]
    raw = '{"lines": [{"i": 0, "text": "我是海童啊走在"}, {"i": 7, "text": "你的眼眸"}]}'
    monkeypatch.setattr(lyrics_service, "_generate", lambda payload: raw)
    assert lyrics_service.segment_lines("uri", "audio/mpeg", words, 100) == [
        {"time": 10.0, "text": "我是海童啊走在"},
        {"time": 12.8, "text": "你的眼眸"},
    ]

@pytest.mark.parametrize("raw", [
    "not json",
    '{"lines": []}',
    '{"lines": [{"i": 0, "text": ""}]}',
    '{"lines": [{"i": 5, "text": "Ca dài."}, {"i": 0, "text": "Em ơi hát một bài"}]}',
    '{"lines": [{"i": 7, "text": "Ngoài phạm vi"}]}',
    '{"lines": [{"i": true, "text": "Em ơi hát một bài ca dài"}]}',
    '{"lines": [{"i": null, "time": 500.0, "text": "Em ơi hát một bài ca dài"}]}',
    '{"lines": [{"i": 0, "text": "Em"}]}',
])
def test_segment_lines_falls_back_to_pause_grouping_when_output_is_invalid(monkeypatch, raw):
    monkeypatch.setattr(lyrics_service, "_generate", lambda payload: raw)
    assert lyrics_service.segment_lines("uri", "audio/mpeg", SEGMENT_WORDS, 100) == lyrics_service.group_words(SEGMENT_WORDS)

def test_segment_lines_falls_back_when_model_call_fails(monkeypatch):
    def fail(payload):
        raise synthesis_service.SynthesisError("AI service is busy", 503)
    monkeypatch.setattr(lyrics_service, "_generate", fail)
    assert lyrics_service.segment_lines("uri", "audio/mpeg", SEGMENT_WORDS, 100) == lyrics_service.group_words(SEGMENT_WORDS)


TRANSLATION_DRAFT = [{"time": 1.0, "text": "我爱你"}, {"time": 5.0, "text": "你好"}]

def test_translation_parses_pinyin_and_vietnamese_per_line_in_index_order():
    raw = '{"language": "Chinese (Mandarin)", "mode": "pinyin_vi", "lines": [{"i": 1, "pinyin": "nǐ hǎo", "vi": "Xin chào"}, {"i": 0, "pinyin": "wǒ ài nǐ", "vi": "Anh yêu em"}]}'
    assert lyrics_service._parse_translation(raw, 2) == {
        "language": "Chinese (Mandarin)",
        "required": True,
        "mode": "pinyin_vi",
        "title": None,
        "lines": [{"pinyin": "wǒ ài nǐ", "vi": "Anh yêu em"}, {"pinyin": "nǐ hǎo", "vi": "Xin chào"}],
    }

def test_translation_parses_translated_title_when_the_song_has_one():
    raw = '{"language": "Chinese (Mandarin)", "mode": "pinyin_vi", "title": {"pinyin": "Ài nǐ", "vi": "Yêu em"}, "lines": [{"i": 0, "pinyin": "wǒ ài nǐ", "vi": "Anh yêu em"}, {"i": 1, "pinyin": "nǐ hǎo", "vi": "Xin chào"}]}'
    translation = lyrics_service._parse_translation(raw, 2, has_title=True)
    assert translation["title"] == {"pinyin": "Ài nǐ", "vi": "Yêu em"}

@pytest.mark.parametrize("raw", [
    '{"language": "English", "mode": "vi", "lines": [{"i": 0, "vi": "Một"}, {"i": 1, "vi": "Hai"}]}',
    '{"language": "English", "mode": "vi", "title": null, "lines": [{"i": 0, "vi": "Một"}, {"i": 1, "vi": "Hai"}]}',
])
def test_translation_rejects_missing_title_when_the_song_has_one(raw):
    assert lyrics_service._parse_translation(raw, 2, has_title=True) is None

def test_translation_none_mode_for_vietnamese_lyrics():
    raw = '{"language": "Vietnamese", "mode": "none", "lines": []}'
    assert lyrics_service._parse_translation(raw, 2) == {"language": "Vietnamese", "required": False, "mode": "none", "title": None, "lines": []}

@pytest.mark.parametrize("raw", [
    '{"language": "", "mode": "vi", "lines": []}',
    '{"language": "English", "mode": "romaji", "lines": []}',
    '{"language": "English", "mode": "vi", "lines": [{"i": 0, "vi": "Một"}]}',
    '{"language": "English", "mode": "vi", "lines": [{"i": 0, "vi": "Một"}, {"i": 0, "vi": "Hai"}]}',
    '{"language": "English", "mode": "vi", "lines": [{"i": 0, "vi": "Một"}, {"i": 5, "vi": "Hai"}]}',
    '{"language": "English", "mode": "vi", "lines": [{"i": 0, "vi": "Một"}, {"i": 1, "vi": " "}]}',
    '{"language": "Chinese (Mandarin)", "mode": "pinyin_vi", "lines": [{"i": 0, "vi": "Một"}, {"i": 1, "vi": "Hai"}]}',
])
def test_translation_rejects_malformed_output(raw):
    assert lyrics_service._parse_translation(raw, 2) is None

def test_translate_lyrics_returns_none_when_model_call_fails(monkeypatch):
    def fail(payload):
        raise synthesis_service.SynthesisError("AI service is busy", 503)
    monkeypatch.setattr(lyrics_service, "_generate", fail)
    assert lyrics_service.translate_lyrics(TRANSLATION_DRAFT) is None

def test_regenerate_replaces_saved_ai_lyrics_and_its_translation_only_on_success(temp_db, monkeypatch):
    track = {"track_id": "m1", "duration": 200}
    old_lyrics = {"lines": [{"time": 1.0, "text": "Old"}]}
    new_lyrics = {"lines": [{"time": 2.0, "text": "New"}]}
    old_translation = {"language": "English", "required": True, "mode": "vi", "lines": [{"vi": "Cũ"}]}
    lyrics_service.save_lyrics("m1", "ai", old_lyrics, old_translation)
    monkeypatch.setattr(lyrics_service, "_transcribe_track", lambda t: new_lyrics["lines"])
    monkeypatch.setattr(lyrics_service, "translate_lyrics", lambda lines, title=None: None)

    assert lyrics_service.generate_lyrics(track) == {"source": "ai", "lyrics": old_lyrics, "translation": old_translation}
    assert lyrics_service.generate_lyrics(track, regenerate=True) == {"source": "ai", "lyrics": new_lyrics, "translation": None}
    assert lyrics_service.get_stored_lyrics("m1") == {"source": "ai", "lyrics": new_lyrics, "translation": None}

    def fail(t):
        raise synthesis_service.SynthesisError("AI service is busy", 503)
    monkeypatch.setattr(lyrics_service, "_transcribe_track", fail)
    with pytest.raises(synthesis_service.SynthesisError):
        lyrics_service.generate_lyrics(track, regenerate=True)
    assert lyrics_service.get_stored_lyrics("m1")["lyrics"] == new_lyrics

def test_saved_lyrics_are_served_without_calling_lrclib(temp_db, monkeypatch):
    from backend.youtube import subscriptions
    monkeypatch.setattr(subscriptions.extractor, "_sync_playlist", lambda *args: 1)
    _seed_yt_video("m1", YT_ALPHA)
    _seed_yt_playlist("PLmusic", "Chill", ["m1"])
    headers = _create_user("Cy")
    assert client.post("/api/yt/subscriptions", json={"kind": "playlist", "source_id": "PLmusic"}, headers=headers).status_code == 201

    lyrics = {"lines": [{"time": 12.1, "text": "Em ơi"}]}
    lyrics_service.save_lyrics("m1", "ai", lyrics)
    monkeypatch.setattr(lyrics_service, "fetch_lrclib", lambda track: pytest.fail("LRCLIB should not be called"))
    monkeypatch.setattr(lyrics_service, "translate_lyrics", lambda lines, title=None: None)

    resp = client.get("/api/music/tracks/m1/lyrics", headers=headers)
    assert resp.status_code == 200, resp.text
    assert resp.json() == {"source": "ai", "lyrics": lyrics, "translation": None}

class _FakeLrclibResponse:
    def __init__(self, status_code, body):
        self.status_code = status_code
        self._body = body

    def json(self):
        return self._body

def test_static_lrclib_text_is_not_saved_so_ai_stays_available(temp_db, monkeypatch):
    track = {"track_id": "m1", "title": "Song", "artist": "Artist", "duration": 200}
    static_item = {"plainLyrics": "Just static words", "syncedLyrics": None, "duration": 200}

    def fake_get(url, **kwargs):
        return _FakeLrclibResponse(200, static_item if url.endswith("/get") else [static_item])

    monkeypatch.setattr(lyrics_service.requests, "get", fake_get)

    assert lyrics_service.find_lyrics(track) == {"source": None, "lyrics": None, "translation": None}
    assert lyrics_service.get_stored_lyrics("m1") is None

def test_stored_static_row_does_not_block_timed_lrclib_match(temp_db, monkeypatch):
    track = {"track_id": "m1", "title": "Song", "artist": "Artist", "duration": 200}
    lyrics_service.save_lyrics("m1", "lrclib", {"plain": "Old static row"})
    synced_item = {"syncedLyrics": "[00:12.10] Em ơi", "duration": 200}
    monkeypatch.setattr(lyrics_service.requests, "get", lambda url, **kwargs: _FakeLrclibResponse(200, synced_item))
    monkeypatch.setattr(lyrics_service, "translate_lyrics", lambda lines, title=None: None)

    result = lyrics_service.find_lyrics(track)
    assert result["source"] == "lrclib"
    assert result["lyrics"] == {"lines": [{"time": 12.1, "text": "Em ơi"}]}

def test_timed_lrclib_lyrics_are_translated_once_and_the_result_is_saved(temp_db, monkeypatch):
    track = {"track_id": "m1", "title": "Song", "artist": "Artist", "duration": 200}
    synced_item = {"syncedLyrics": "[00:12.10] Em ơi", "duration": 200}
    monkeypatch.setattr(lyrics_service.requests, "get", lambda url, **kwargs: _FakeLrclibResponse(200, synced_item))
    translation = {"language": "Vietnamese", "required": False, "mode": "none", "lines": []}
    monkeypatch.setattr(lyrics_service, "translate_lyrics", lambda lines, title=None: translation)

    assert lyrics_service.find_lyrics(track)["translation"] == translation
    monkeypatch.setattr(lyrics_service, "translate_lyrics", lambda lines, title=None: pytest.fail("saved translation should be reused"))
    assert lyrics_service.find_lyrics(track)["translation"] == translation

def test_failed_translation_is_retried_on_next_read_then_saved(temp_db, monkeypatch):
    track = {"track_id": "m1", "duration": 200}
    lyrics = {"lines": [{"time": 1.0, "text": "Hello"}]}
    translation = {"language": "English", "required": True, "mode": "vi", "lines": [{"vi": "Xin chào"}]}
    lyrics_service.save_lyrics("m1", "ai", lyrics)

    monkeypatch.setattr(lyrics_service, "translate_lyrics", lambda lines, title=None: None)
    assert lyrics_service.find_lyrics(track) == {"source": "ai", "lyrics": lyrics, "translation": None}

    monkeypatch.setattr(lyrics_service, "translate_lyrics", lambda lines, title=None: translation)
    assert lyrics_service.find_lyrics(track) == {"source": "ai", "lyrics": lyrics, "translation": translation}
    assert lyrics_service.get_stored_lyrics("m1")["translation"] == translation

def test_translation_saved_before_titles_is_retranslated_on_next_read(temp_db, monkeypatch):
    track = {"track_id": "m1", "title": "Bài hát", "duration": 200}
    lyrics = {"lines": [{"time": 1.0, "text": "Hello"}]}
    legacy = {"language": "English", "required": True, "mode": "vi", "lines": [{"vi": "Xin chào"}]}
    lyrics_service.save_lyrics("m1", "ai", lyrics, legacy)
    seen = {}

    def translate(lines, title=None):
        seen["title"] = title
        return {"language": "English", "required": True, "mode": "vi", "title": {"vi": "Bài hát"}, "lines": [{"vi": "Xin chào"}]}

    monkeypatch.setattr(lyrics_service, "translate_lyrics", translate)
    assert lyrics_service.find_lyrics(track)["translation"]["title"] == {"vi": "Bài hát"}
    assert seen["title"] == "Bài hát"

def test_failed_retry_keeps_saved_translation_without_title(temp_db, monkeypatch):
    track = {"track_id": "m1", "title": "Bài hát", "duration": 200}
    lyrics = {"lines": [{"time": 1.0, "text": "Hello"}]}
    legacy = {"language": "English", "required": True, "mode": "vi", "lines": [{"vi": "Xin chào"}]}
    lyrics_service.save_lyrics("m1", "ai", lyrics, legacy)
    monkeypatch.setattr(lyrics_service, "translate_lyrics", lambda lines, title=None: None)

    assert lyrics_service.find_lyrics(track)["translation"] == legacy
    assert lyrics_service.get_stored_lyrics("m1")["translation"] == legacy

def test_translate_lyrics_sends_title_with_lines_to_the_model(monkeypatch):
    sent = {}

    def fake_generate(payload):
        sent.update(json.loads(payload["contents"][0]["parts"][0]["text"]))
        return '{"language": "English", "mode": "vi", "title": {"vi": "Bài hát"}, "lines": [{"i": 0, "vi": "Một"}, {"i": 1, "vi": "Hai"}]}'

    monkeypatch.setattr(lyrics_service, "_generate", fake_generate)
    translation = lyrics_service.translate_lyrics(TRANSLATION_DRAFT, "Song")
    assert sent == {"title": "Song", "lines": [{"i": 0, "text": "我爱你"}, {"i": 1, "text": "你好"}]}
    assert translation["title"] == {"vi": "Bài hát"}

def test_translate_lyrics_skips_blank_lines_and_keeps_alignment(monkeypatch):
    sent = {}

    def fake_generate(payload):
        sent.update(json.loads(payload["contents"][0]["parts"][0]["text"]))
        return '{"language": "English", "mode": "vi", "title": null, "lines": [{"i": 0, "vi": "Một"}, {"i": 1, "vi": "Hai"}]}'

    monkeypatch.setattr(lyrics_service, "_generate", fake_generate)
    lines = [{"time": 1.0, "text": "One"}, {"time": 2.0, "text": "  "}, {"time": 3.0, "text": "Two"}, {"time": 4.0, "text": ""}]
    translation = lyrics_service.translate_lyrics(lines)
    assert sent == {"title": "", "lines": [{"i": 0, "text": "One"}, {"i": 1, "text": "Two"}]}
    assert translation["lines"] == [{"vi": "Một"}, {"vi": ""}, {"vi": "Hai"}, {"vi": ""}]

def _seed_yt_playlist(playlist_id, title, video_ids):
    with get_db() as conn:
        conn.execute(
            "INSERT INTO yt_playlists (playlist_id, title, channel_name, url, thumbnail_url, video_count, last_synced_at, created_at) VALUES (?, ?, '', '', '', ?, '', '2024-01-01T00:00:00+00:00')",
            (playlist_id, title, len(video_ids)),
        )
        for position, video_id in enumerate(video_ids):
            conn.execute(
                "INSERT INTO yt_playlist_items (playlist_id, video_id, position) VALUES (?, ?, ?)",
                (playlist_id, video_id, position),
            )
        conn.commit()

def test_music_is_limited_to_subscribed_yt_playlists(temp_db, monkeypatch):
    from backend.youtube import subscriptions
    monkeypatch.setattr(subscriptions.extractor, "_sync_playlist", lambda *args: 1)
    _seed_yt_video("m1", YT_ALPHA)
    _seed_yt_video("m2", YT_ALPHA)
    _seed_yt_playlist("PLmusic", "Chill", ["m1"])
    headers = _create_user("Ben")

    assert client.get("/api/music/tracks", headers=headers).json()["tracks"] == []

    resp = client.post("/api/yt/subscriptions", json={"kind": "playlist", "source_id": "PLmusic"}, headers=headers)
    assert resp.status_code == 201, resp.text
    tracks = client.get("/api/music/tracks", headers=headers).json()["tracks"]
    assert [t["track_id"] for t in tracks] == ["m1"]
    assert tracks[0]["stream_url"] == "/api/yt/hls/m1/audio.m3u8"
    collections = client.get("/api/music/collections", headers=headers).json()["collections"]
    assert [(c["name"], c["track_count"]) for c in collections] == [("Chill", 1)]

    assert client.post("/api/music/tracks/m1/played", headers=headers).status_code < 400
    home = client.get("/api/music/home", headers=headers).json()
    assert [c["name"] for c in home["random_collections"]] == ["Chill"]
    assert [t["track_id"] for t in home["random_tracks"]] == ["m1"]

def test_played_and_favorited_tracks_outside_subscriptions_are_listed(temp_db):
    _seed_yt_video("x1", YT_ALPHA)
    headers = _create_user("Cara")

    assert client.post("/api/music/tracks/x1/played", headers=headers).status_code < 400
    assert client.put("/api/music/tracks/x1/favorite", json={"favorite": True}, headers=headers).status_code < 400
    home = client.get("/api/music/home", headers=headers).json()
    assert [t["track_id"] for t in home["recently_played"]] == ["x1"]
    assert [t["track_id"] for t in home["favorites"]] == ["x1"]
    favorites = client.get("/api/music/favorites", headers=headers).json()["tracks"]
    assert [t["track_id"] for t in favorites] == ["x1"]
    assert [t["track_id"] for t in home["random_tracks"]] == []

def test_adding_playlist_imports_tracks_and_removal_is_per_user(temp_db, monkeypatch):
    from backend.youtube import live
    calls = []

    def extract(url, **kwargs):
        calls.append((url, kwargs))
        return {
            "title": "Imported", "channel": "Creator",
            "entries": [
                {"id": "a1b2c3d4e5f", "title": "First", "channel": "Creator"},
                {"id": "b1b2c3d4e5f", "title": "Second", "channel": "Creator"},
            ],
        }

    monkeypatch.setattr(live, "_extract", extract)
    first, second = _create_user("First"), _create_user("Second")
    payload = {"kind": "playlist", "source_id": "PLtest"}
    assert client.post("/api/yt/subscriptions", json=payload, headers=first).status_code == 201
    assert len(calls) == 1
    assert calls[0][1]["playlistend"] == 200
    collections = client.get("/api/music/collections", headers=first).json()["collections"]
    assert [(c["playlist_id"], c["name"], c["track_count"]) for c in collections] == [("PLtest", "Imported", 2)]
    tracks = client.get("/api/music/collections/by-id/PLtest", headers=first).json()["tracks"]
    assert [t["title"] for t in tracks] == ["First", "Second"]
    assert client.get("/api/music/collections/by-id/PLtest", headers=second).status_code == 404
    assert client.post("/api/yt/subscriptions", json=payload, headers=second).status_code == 201
    assert client.delete("/api/yt/subscriptions/playlist/PLtest", headers=first).status_code == 204
    assert client.get("/api/music/collections", headers=first).json()["collections"] == []
    assert len(client.get("/api/music/collections/by-id/PLtest", headers=second).json()["tracks"]) == 2

def test_failed_playlist_import_does_not_create_subscription(temp_db, monkeypatch):
    from fastapi import HTTPException
    from backend.youtube import live

    def fail(*args, **kwargs):
        raise HTTPException(status_code=502, detail="Playlist unavailable")

    monkeypatch.setattr(live, "_extract", fail)
    headers = _create_user("Ann")
    response = client.post("/api/yt/subscriptions", json={"kind": "playlist", "source_id": "PLbad"}, headers=headers)
    assert response.status_code == 502
    assert response.json()["detail"] == "Playlist unavailable"
    assert client.get("/api/yt/subscriptions", headers=headers).json() == []

def test_manual_playlist_sync_picks_up_new_items_for_subscribers_only(temp_db, monkeypatch):
    from backend.youtube import live
    entries = [{"id": "a1b2c3d4e5f", "title": "First", "channel": "Creator"}]
    monkeypatch.setattr(live, "_extract", lambda url, **kwargs: {"title": "Synced", "channel": "Creator", "entries": list(entries)})
    headers = _create_user("Ann")
    assert client.post("/api/yt/subscriptions", json={"kind": "playlist", "source_id": "PLsync"}, headers=headers).status_code == 201

    entries.append({"id": "b1b2c3d4e5f", "title": "Second", "channel": "Creator"})
    resp = client.post("/api/yt/subscriptions/playlist/PLsync/sync", headers=headers)
    assert resp.status_code == 200, resp.text
    assert resp.json()["track_count"] == 2
    tracks = client.get("/api/music/collections/by-id/PLsync", headers=headers).json()["tracks"]
    assert [t["title"] for t in tracks] == ["First", "Second"]

    assert client.post("/api/yt/subscriptions/playlist/PLnotmine/sync", headers=headers).status_code == 404

def test_adding_any_youtube_video_to_own_playlist_stores_it_first(temp_db, monkeypatch):
    from backend.youtube import live
    calls = []

    def extract(url, **kwargs):
        calls.append(url)
        return {"id": "x1y2z3a4b5c", "title": "Outside", "channel": "Other", "channel_id": "UCother", "duration": 180, "upload_date": "20240105"}

    monkeypatch.setattr(live, "_extract", extract)
    ann, ben = _create_user("Ann"), _create_user("Ben")
    playlist_id = client.post("/api/music/playlists", json={"name": "Mix"}, headers=ann).json()["playlist_id"]

    assert client.post(f"/api/music/playlists/{playlist_id}/tracks", json={"track_id": "x1y2z3a4b5c"}, headers=ben).status_code == 404
    assert calls == []

    resp = client.post(f"/api/music/playlists/{playlist_id}/tracks", json={"track_id": "x1y2z3a4b5c"}, headers=ann)
    assert resp.status_code == 201, resp.text
    assert len(calls) == 1
    tracks = client.get(f"/api/music/playlists/{playlist_id}", headers=ann).json()["tracks"]
    assert [(t["track_id"], t["title"]) for t in tracks] == [("x1y2z3a4b5c", "Outside")]

def test_adding_stored_video_to_playlist_does_not_refetch_it(temp_db, monkeypatch):
    from fastapi import HTTPException
    from backend.youtube import live
    _seed_yt_video("s1t2o3r4e5d", YT_ALPHA)

    def fail(*args, **kwargs):
        raise HTTPException(status_code=502, detail="should not be called")

    monkeypatch.setattr(live, "_extract", fail)
    headers = _create_user("Ann")
    playlist_id = client.post("/api/music/playlists", json={"name": "Mix"}, headers=headers).json()["playlist_id"]
    assert client.post(f"/api/music/playlists/{playlist_id}/tracks", json={"track_id": "s1t2o3r4e5d"}, headers=headers).status_code == 201

def test_importing_shared_youtube_url_makes_it_available_to_watch_page(temp_db, monkeypatch):
    from backend.youtube import live
    monkeypatch.setattr(live, "_extract", lambda url, **kwargs: {"id": "p1l2a3y4e5d", "title": "Shared", "channel": "Creator", "channel_id": "UCshared", "duration": 60})
    headers = _create_user("Ann")
    assert client.get("/api/videos/p1l2a3y4e5d/details", headers=headers).status_code == 404

    assert client.post("/api/yt/video/p1l2a3y4e5d/import", headers=headers).status_code == 200
    assert client.get("/api/videos/p1l2a3y4e5d/details", headers=headers).json()["title"] == "Shared"

def test_frontend_is_served_with_revalidation(temp_db):
    assert client.get("/").headers["cache-control"] == "no-cache"

def test_collections_with_same_title_are_distinguished_by_id(temp_db, monkeypatch):
    from backend.youtube import subscriptions
    monkeypatch.setattr(subscriptions.extractor, "_sync_playlist", lambda *args: 1)
    _seed_yt_video("m1", YT_ALPHA)
    _seed_yt_video("m2", YT_ALPHA)
    _seed_yt_playlist("PLone", "Same title", ["m1"])
    _seed_yt_playlist("PLtwo", "Same title", ["m2"])
    headers = _create_user("Ann")
    for playlist_id in ("PLone", "PLtwo"):
        assert client.post("/api/yt/subscriptions", json={"kind": "playlist", "source_id": playlist_id}, headers=headers).status_code == 201
    for playlist_id, video_id in (("PLone", "m1"), ("PLtwo", "m2")):
        tracks = client.get(f"/api/music/collections/by-id/{playlist_id}", headers=headers).json()["tracks"]
        assert [track["track_id"] for track in tracks] == [video_id]

def test_playlist_search_uses_counts_from_result_renderers(monkeypatch):
    from backend.youtube import live
    monkeypatch.setattr(live, "_extract", lambda *args, **kwargs: {"entries": [
        {"id": "PLone", "title": "One"}, {"id": "PLtwo", "title": "Two"},
        {"id": "PLzero", "title": "Empty", "playlist_count": 0},
    ]})
    page = {"items": [
        {"playlistRenderer": {"playlistId": "PLone", "videoCountText": {"simpleText": "1,234 videos"}}},
        {"lockupViewModel": {"contentId": "PLtwo", "contentType": "LOCKUP_CONTENT_TYPE_PLAYLIST",
                             "contentImage": {"thumbnailBadgeViewModel": {"text": "35 videos"}}}},
    ]}
    monkeypatch.setattr(live, "_fetch_page", lambda url: (page, {}))
    assert [p["video_count"] for p in live.search_playlists("music")["playlists"]] == [1234, 35, 0]

def test_extractor_skips_untitled_unavailable_entries(temp_db):
    from youtube_metadata_extractor import __main__ as extractor
    now = "2024-01-01T00:00:00+00:00"
    removed = {"id": "dQw4w9WgXcQ", "title": None, "duration": None, "channel": None}
    available = {"id": "a1b2c3d4e5f", "title": "Real title", "duration": 60, "channel": "Alpha"}

    with get_db() as conn:
        prepared = [extractor._prepare_entry(conn, entry, extractor._DetailBudget(0), now) for entry in (removed, available)]
        for values in prepared:
            if values:
                extractor._write_entry(conn, values)
        conn.commit()
        rows = conn.execute("SELECT video_id, title FROM yt_videos ORDER BY video_id").fetchall()

    assert [values and values[0] for values in prepared] == [None, "a1b2c3d4e5f"]
    assert [(r["video_id"], r["title"]) for r in rows] == [("a1b2c3d4e5f", "Real title")]

def test_extractor_requests_vietnamese_titles(temp_db, monkeypatch):
    from youtube_metadata_extractor import __main__ as extractor
    calls = []
    monkeypatch.setattr(extractor.live, "_extract", lambda url, **kwargs: calls.append(kwargs) or {"entries": []})
    now = "2024-01-01T00:00:00+00:00"

    with get_db() as conn:
        extractor._sync_channel(conn, "UCSJ4gkVC6NrvII8umztf0Ow", 5, extractor._DetailBudget(0), now)
        extractor._sync_playlist(conn, "PLabcdefghijklmnop", 5, extractor._DetailBudget(0), now)

    assert len(calls) == 2
    assert all(kwargs["extractor_args"] == {"youtube": {"lang": ["vi"]}} for kwargs in calls)

def test_channel_search_reads_channel_renderers_and_skips_invalid_ids():
    from backend.youtube import live
    data = {"contents": [
        {"channelRenderer": {"channelId": "UCSJ4gkVC6NrvII8umztf0Ow", "title": {"simpleText": "Lofi Girl"},
                             "thumbnail": {"thumbnails": [{"url": "//yt3.example/a=s88"}, {"url": "//yt3.example/a=s176"}]}}},
        {"channelRenderer": {"channelId": "not-a-channel", "title": {"simpleText": "Broken"}}},
    ]}

    assert live._channel_cards(data) == [
        {"id": "UCSJ4gkVC6NrvII8umztf0Ow", "name": "Lofi Girl", "thumbnail": "https://yt3.example/a=s176"},
    ]

def test_yt_subscription_rejects_unknown_kind(temp_db):
    headers = _create_user("Ann")

    resp = client.post("/api/yt/subscriptions", json={"kind": "video", "source_id": "dQw4w9WgXcQ"}, headers=headers)
    assert resp.status_code == 400
    resp = client.delete("/api/yt/subscriptions/video/dQw4w9WgXcQ", headers=headers)
    assert resp.status_code == 400

def test_yt_playback_streams_hls_without_a_videos_row(temp_db, monkeypatch):
    _seed_yt_video("yt1", YT_ALPHA)
    monkeypatch.setattr(playback_service.live, "video", lambda video_id: {"qualities": [], "audio_tracks": [], "subtitles": []})
    headers = _create_user("Ann")

    body = client.get("/api/videos/yt1/playback", headers=headers).json()
    assert body["hls_url"] == "/api/yt/hls/yt1/master.m3u8"
    assert body["media_type"] == "youtube"
    assert body["audio_tracks"] == [] and body["subtitles"] == []

    audio = client.get("/api/videos/yt1/playback?mode=audio", headers=headers).json()
    assert audio["hls_url"] == "/api/yt/hls/yt1/audio.m3u8"

def test_yt_playback_offers_renditions_audio_and_subtitles(temp_db, monkeypatch):
    _seed_yt_video("yt1", YT_ALPHA)
    info = {
        "qualities": [{"height": 1080}, {"height": 480}],
        "audio_tracks": [
            {"format_id": "a1", "language": "en", "label": "English (original)", "codec": "mp4a.40.2"},
            {"format_id": "a2", "language": "fr", "label": "French", "codec": "opus"},
        ],
        "default_audio": "a1",
        "subtitles": [{"lang": "en", "name": "English", "auto": False}],
    }
    monkeypatch.setattr(playback_service.live, "video", lambda video_id: info)
    headers = _create_user("Ann")

    body = client.get("/api/videos/yt1/playback?quality=720p&audio_stream_index=a2", headers=headers).json()
    assert body["current_quality"] == "480p"
    assert body["hls_url"] == "/api/yt/hls/yt1/master.m3u8?height=480&audio=a2"
    assert body["selected_audio_index"] == "a2"
    assert [q["id"] for q in body["qualities"]] == ["auto", "1080p", "480p"]
    assert all(q["mb_per_hour"] is not None for q in body["qualities"])
    assert [t["index"] for t in body["audio_tracks"]] == ["a1", "a2"]
    assert body["subtitles"][0]["url"] == "/api/yt/video/yt1/subtitle?lang=en&auto=false"

    default = client.get("/api/videos/yt1/playback", headers=headers).json()
    assert default["current_quality"] == "auto"
    assert default["selected_audio_index"] == "a1"
    assert default["hls_url"] == "/api/yt/hls/yt1/master.m3u8"

def test_yt_progress_is_saved_as_youtube_media(temp_db):
    _seed_yt_video("yt1", YT_ALPHA)
    headers = _create_user("Ann")

    resp = client.post("/api/videos/yt1/progress", json={"position": 40, "duration": 600}, headers=headers)
    assert resp.status_code == 200, resp.text
    with get_db() as conn:
        row = conn.execute("SELECT media_type, playback_position FROM user_progress WHERE media_id = 'yt1'").fetchone()
    assert row["media_type"] == "youtube"
    assert row["playback_position"] == 40
    assert client.get("/api/videos/yt1/playback", headers=headers).json()["playback_position"] == 40

def test_progress_is_isolated_per_user(temp_db):
    _seed_yt_video("a1", YT_ALPHA)
    ann = _create_user("Ann")
    ben = _create_user("Ben")

    resp = client.post("/api/videos/a1/progress", json={"position": 40, "duration": 100}, headers=ann)
    assert resp.status_code == 200
    assert resp.json()["user_id"] == ann["X-MyTube-User"]

    ann_video = client.get("/api/videos/a1/playback", headers=ann).json()
    ben_video = client.get("/api/videos/a1/playback", headers=ben).json()
    assert ann_video["playback_position"] == 40
    assert ben_video["playback_position"] == 0
    assert ben_video["watched"] is False

def test_deleting_user_removes_their_subscriptions_and_progress(temp_db):
    _seed_yt_video("a1", YT_ALPHA)
    ann = _create_user("Ann")
    client.post("/api/yt/subscriptions", json={"kind": "channel", "source_id": YT_ALPHA}, headers=ann)
    client.post("/api/videos/a1/progress", json={"position": 40, "duration": 100}, headers=ann)
    with get_db() as conn:
        conn.execute("INSERT INTO user_ai_notes (user_id, media_id, subtitle_label, markdown, created_at) VALUES (?, 'a1', 'English', 'note', '2024-01-01T00:00:00+00:00')", (ann["X-MyTube-User"],))
        conn.execute("INSERT INTO user_ai_messages (user_id, media_id, role, content, subtitle_label, created_at) VALUES (?, 'a1', 'user', 'q', 'English', '2024-01-01T00:00:00+00:00')", (ann["X-MyTube-User"],))
        conn.commit()

    assert client.delete(f"/api/users/{ann['X-MyTube-User']}").status_code == 204
    assert all(u["user_id"] != ann["X-MyTube-User"] for u in client.get("/api/users").json())
    assert client.delete(f"/api/users/{ann['X-MyTube-User']}").status_code == 404
    with get_db() as conn:
        assert conn.execute("SELECT COUNT(*) FROM user_yt_subscriptions").fetchone()[0] == 0
        assert conn.execute("SELECT COUNT(*) FROM user_progress").fetchone()[0] == 0
        assert conn.execute("SELECT COUNT(*) FROM user_ai_notes").fetchone()[0] == 0
        assert conn.execute("SELECT COUNT(*) FROM user_ai_messages").fetchone()[0] == 0

def test_unwatched_recent_count_only_covers_subscribed_videos_from_last_day(temp_db):
    today = datetime.now(timezone.utc).date()
    _seed_yt_video("fresh", YT_ALPHA, today.isoformat())
    _seed_yt_video("fresh_watched", YT_ALPHA, today.isoformat())
    _seed_yt_video("fresh_other", YT_BETA, today.isoformat())
    _seed_yt_video("stale", YT_ALPHA, (today - timedelta(days=3)).isoformat())
    headers = _create_user("Ann")
    resp = client.post("/api/yt/subscriptions", json={"kind": "channel", "source_id": YT_ALPHA}, headers=headers)
    assert resp.status_code == 201, resp.text
    client.post("/api/videos/fresh_watched/progress", json={"position": 100, "duration": 100}, headers=headers)

    assert client.get("/api/stats", headers=headers).json()["unwatched_recent_videos"] == 1

def test_channel_filter_applies_keyword_or_length_and_views_per_channel(temp_db):
    _seed_yt_video("py", YT_ALPHA, duration=600, title="Python basics", view_count=500)
    _seed_yt_video("rust", YT_ALPHA, duration=600, title="Rust advanced", view_count=500)
    _seed_yt_video("upper", YT_ALPHA, duration=600, title="PYTHON caps", view_count=500)
    _seed_yt_video("go", YT_ALPHA, duration=600, title="Go intro", view_count=500)
    _seed_yt_video("short", YT_ALPHA, duration=60, title="Python short", view_count=500)
    _seed_yt_video("long", YT_ALPHA, duration=7200, title="Python long", view_count=500)
    _seed_yt_video("quiet", YT_ALPHA, duration=600, title="Python quiet", view_count=5)
    _seed_yt_video("beta", YT_BETA, duration=600, title="Go beta", view_count=5)
    ann = _create_user("Ann")
    bob = _create_user("Bob")
    for headers in (ann, bob):
        for channel_id in (YT_ALPHA, YT_BETA):
            resp = client.post("/api/yt/subscriptions", json={"kind": "channel", "source_id": channel_id}, headers=headers)
            assert resp.status_code == 201, resp.text

    resp = client.put(
        f"/api/yt/channels/{YT_ALPHA}/filter",
        json={"keyword": "python|rust", "min_minutes": 5, "max_minutes": 20, "min_views": 100},
        headers=ann,
    )
    assert resp.status_code == 200, resp.text

    ann_ids = {item["video_id"] for item in client.get("/api/home", headers=ann).json()["items"]}
    assert ann_ids == {"py", "rust", "upper", "beta"}
    bob_ids = {item["video_id"] for item in client.get("/api/home", headers=bob).json()["items"]}
    assert {"go", "quiet", "short", "long"} <= bob_ids

def test_channel_filter_validates_range_normalizes_keywords_and_clears_when_empty(temp_db):
    headers = _create_user("Ann")
    url = f"/api/yt/channels/{YT_ALPHA}/filter"

    resp = client.put(url, json={"min_minutes": 30, "max_minutes": 10}, headers=headers)
    assert resp.status_code == 400

    resp = client.put(url, json={"keyword": " python | | rust "}, headers=headers)
    assert resp.json()["keyword"] == "python|rust"

    client.put(url, json={}, headers=headers)
    assert client.get(url, headers=headers).json()["keyword"] is None

def test_continue_watching_lists_recent_unfinished_youtube_videos(temp_db):
    for i in range(12):
        _seed_yt_video(f"v{i}", YT_ALPHA)
    _seed_yt_video("done", YT_ALPHA)
    headers = _create_user("Ann")
    for i in range(12):
        client.post(f"/api/videos/v{i}/progress", json={"position": 100, "duration": 600}, headers=headers)
    client.post("/api/videos/done/progress", json={"position": 100, "duration": 600}, headers=headers)
    client.post("/api/videos/done/watched", headers=headers)
    with get_db() as conn:
        for i in range(12):
            conn.execute(
                "UPDATE user_progress SET updated_at = ? WHERE media_id = ?",
                (f"2024-01-{i + 1:02d}T00:00:00+00:00", f"v{i}"),
            )
        conn.commit()

    items = client.get("/api/home/continue-watching", headers=headers).json()["items"]
    assert [item["video_id"] for item in items] == [f"v{i}" for i in range(11, 1, -1)]

def test_recent_continue_watching_mode_includes_finished_videos(temp_db):
    _seed_yt_video("unfinished", YT_ALPHA)
    _seed_yt_video("finished", YT_ALPHA)
    _seed_yt_video("untouched", YT_ALPHA)
    headers = _create_user("Ann")
    client.post("/api/videos/unfinished/progress", json={"position": 100, "duration": 600}, headers=headers)
    client.post("/api/videos/finished/progress", json={"position": 100, "duration": 600}, headers=headers)
    client.post("/api/videos/finished/watched", headers=headers)

    in_progress = client.get("/api/home/continue-watching", headers=headers).json()["items"]
    assert [item["video_id"] for item in in_progress] == ["unfinished"]
    recent = client.get("/api/home/continue-watching?mode=recent", headers=headers).json()["items"]
    assert sorted(item["video_id"] for item in recent) == ["finished", "unfinished"]
    assert client.get("/api/home/continue-watching?mode=bogus", headers=headers).status_code == 422

def test_video_details_reads_database_only_for_youtube(temp_db, monkeypatch):
    _seed_yt_video("a1", YT_ALPHA, title="Stored title")
    headers = _create_user("Ann")

    def fail(video_id):
        raise AssertionError("details must not call yt-dlp")
    monkeypatch.setattr(playback_service.live, "video", fail)

    resp = client.get("/api/videos/a1/details", headers=headers)
    assert resp.status_code == 200, resp.text
    assert resp.json()["title"] == "Stored title"
    assert client.get("/api/videos/missing/details", headers=headers).status_code == 404

def test_scan_leaves_youtube_library_untouched(temp_db, monkeypatch):
    import backend.scanner as scanner

    _seed_yt_video("yt1", YT_ALPHA)
    monkeypatch.setattr(scanner, "sync_movies", lambda: {"removed_movies": 0})
    monkeypatch.setattr(scanner, "sync_shows_and_episodes", lambda: {})

    def _fail(*args, **kwargs):
        raise AssertionError("scan must not fetch the legacy YouTube library")

    monkeypatch.setattr(scanner.jellyfin, "get_library_items", _fail)

    scanner.scan_and_sync()

    with get_db() as conn:
        assert [r["video_id"] for r in conn.execute("SELECT video_id FROM yt_videos")] == ["yt1"]

def _seed_movie(movie_id):
    with get_db() as conn:
        conn.execute(
            """INSERT INTO movies (movie_id, title, file_path, jellyfin_item_id, created_at, updated_at)
               VALUES (?, ?, '', ?, '2024-01-01T00:00:00+00:00', '2024-01-01T00:00:00+00:00')""",
            (movie_id, f"Movie {movie_id}", movie_id),
        )
        conn.commit()

def test_movie_sync_removes_items_deleted_in_jellyfin_with_their_progress(temp_db, monkeypatch):
    import backend.scanner as scanner

    _seed_movie("kept")
    _seed_movie("gone")
    with get_db() as conn:
        conn.execute(
            """INSERT INTO user_progress (user_id, media_id, media_type, watched, playback_position, updated_at)
               VALUES ('u1', 'gone', 'movie', 0, 10, '2024-01-01T00:00:00+00:00')"""
        )
        conn.execute(
            "INSERT INTO user_ai_notes (user_id, media_id, subtitle_label, markdown, created_at) VALUES ('u1', 'gone', 'English', 'note', '2024-01-01T00:00:00+00:00')"
        )
        conn.execute(
            "INSERT INTO user_ai_messages (user_id, media_id, role, content, subtitle_label, created_at) VALUES ('u1', 'gone', 'user', 'q', 'English', '2024-01-01T00:00:00+00:00')"
        )
        conn.commit()
    monkeypatch.setattr(scanner.jellyfin, "get_image_bytes", lambda *args, **kwargs: None)

    monkeypatch.setattr(scanner.jellyfin, "get_movie_items", lambda: [{"Id": "kept", "Name": "Movie kept"}])
    assert scanner.sync_movies()["removed_movies"] == 1
    with get_db() as conn:
        assert [r["movie_id"] for r in conn.execute("SELECT movie_id FROM movies")] == ["kept"]
        assert conn.execute("SELECT COUNT(*) FROM user_progress WHERE media_id = 'gone'").fetchone()[0] == 0
        assert conn.execute("SELECT COUNT(*) FROM user_ai_notes WHERE media_id = 'gone'").fetchone()[0] == 0
        assert conn.execute("SELECT COUNT(*) FROM user_ai_messages WHERE media_id = 'gone'").fetchone()[0] == 0

    monkeypatch.setattr(scanner.jellyfin, "get_movie_items", lambda: [])
    assert scanner.sync_movies()["removed_movies"] == 0
    with get_db() as conn:
        assert conn.execute("SELECT COUNT(*) FROM movies").fetchone()[0] == 1

def _paged_response(items, total):
    class _Response:
        def raise_for_status(self):
            pass

        def json(self):
            return {"Items": items, "TotalRecordCount": total}

    return _Response()

def test_movie_and_show_search_matches_available_titles_only(temp_db):
    headers = _create_user("searcher")
    now = "2024-01-01T00:00:00+00:00"
    with get_db() as conn:
        conn.executemany(
            "INSERT INTO movies (movie_id, title, file_path, jellyfin_item_id, file_status, created_at, updated_at) VALUES (?, ?, '', ?, ?, ?, ?)",
            [("m-hit", "Phim Hà Nội", "m-hit", "available", now, now), ("m-gone", "Phim Hà Nội cũ", "m-gone", "missing", now, now)],
        )
        conn.execute(
            "INSERT INTO shows (show_id, title, file_path, jellyfin_item_id, file_status, created_at, updated_at) VALUES ('s-hit', 'Phim Hà Nội', '', 's-hit', 'available', ?, ?)",
            (now, now),
        )
        conn.commit()

    movies = client.get("/api/movies/search", params={"q": "Hà Nội"}, headers=headers).json()["movies"]
    assert [m["movie_id"] for m in movies] == ["m-hit"]
    shows = client.get("/api/shows/search", params={"q": "Hà Nội"}, headers=headers).json()["shows"]
    assert [s["show_id"] for s in shows] == ["s-hit"]
    assert client.get("/api/movies/search", params={"q": "  "}, headers=headers).json() == {"movies": []}

def test_jellyfin_fetch_pages_through_whole_library(monkeypatch):
    import backend.jellyfin_client as jellyfin_client

    monkeypatch.setattr(jellyfin_client, "JELLYFIN_PAGE_SIZE", 2)
    all_items = [{"Id": f"id-{i}"} for i in range(5)]
    jf = JellyfinClient(base_url="http://jf", api_key="k", user_id="u", library_id="l")
    monkeypatch.setattr(
        jf.session, "get",
        lambda url, params, timeout: _paged_response(
            all_items[params["StartIndex"]:params["StartIndex"] + params["Limit"]], len(all_items)
        ),
    )

    assert jf.get_library_items() == all_items

def test_jellyfin_fetch_raises_on_short_read_instead_of_returning_partial_list(monkeypatch):
    jf = JellyfinClient(base_url="http://jf", api_key="k", user_id="u", library_id="l")
    monkeypatch.setattr(jf.session, "get", lambda url, params, timeout: _paged_response([], 3))

    with pytest.raises(RuntimeError):
        jf.get_movie_items()

def test_api():
    print("=== Testing MyTube Backend API ===")
    xavier = next(u for u in client.get("/api/users").json() if u["name"] == "xavier")
    headers = {"X-MyTube-User": xavier["user_id"]}

    
    # 1. Stats
    print("\n[1] Testing /api/stats...")
    resp = client.get("/api/stats", headers=headers)
    assert resp.status_code == 200, resp.text
    stats = resp.json()
    print("  Stats:", stats)
    assert stats["total_videos"] > 0
    assert stats["total_channels"] > 0

    # 2. Home Feed
    print("\n[2] Testing /api/home (Subscription Feed)...")
    resp = client.get("/api/home?limit=10&unplayed_only=true", headers=headers)
    assert resp.status_code == 200, resp.text
    feed = resp.json()
    print(f"  Total unwatched: {feed['total']}, Returned items: {len(feed['items'])}")
    assert isinstance(feed["items"], list)
    if feed["items"]:
        sample_video = feed["items"][0]
    else:
        with get_db() as conn:
            sample_video = dict(conn.execute("SELECT video_id, title, upload_date FROM yt_videos LIMIT 1").fetchone())
    sample_vid = sample_video["video_id"]
    print(f"  Sample video: {sample_vid} - '{sample_video['title']}' ({sample_video['upload_date']})")

    # 3. Playback Info
    print(f"\n[3] Testing /api/videos/{sample_vid}/playback...")
    resp = client.get(f"/api/videos/{sample_vid}/playback", headers=headers)
    assert resp.status_code == 200, resp.text
    pb = resp.json()
    print(f"  Stream URL: {pb['stream_url']}")
    print(f"  HLS URL: {pb['hls_url']}")
    print(f"  Audio tracks count: {len(pb['audio_tracks'])}")
    print(f"  Subtitles count: {len(pb['subtitles'])}")
    assert pb["media_type"] == "youtube" and pb["use_hls"] is True and pb["hls_url"]
    assert pb["stream_url"] is None

    # 4. Progress & Auto-watch threshold (< 30s remaining)
    print("\n[4] Testing /api/videos/{id}/progress...")
    # Test normal progress (not watched)
    resp = client.post(f"/api/videos/{sample_vid}/progress", json={"position": 10.0, "duration": 100.0}, headers=headers)
    assert resp.status_code == 200
    res = resp.json()
    print(f"  Progress at 10s/100s -> watched: {res['watched']}, remaining: {res['remaining_seconds']}")
    assert res["watched"] is False

    # Test auto mark watched when remaining time < 30 seconds
    resp = client.post(f"/api/videos/{sample_vid}/progress", json={"position": 75.0, "duration": 100.0}, headers=headers)
    assert resp.status_code == 200
    res2 = resp.json()
    print(f"  Progress at 75s/100s (25s remaining < 30s) -> watched: {res2['watched']}")
    assert res2["watched"] is True

    # Revert to unwatched
    resp = client.post(f"/api/videos/{sample_vid}/unwatched", headers=headers)
    assert resp.status_code == 200
    print("  Reverted to unwatched status successfully.")

    # 5. Frontend Static Files
    print("\n[5] Testing Frontend Static Files...")
    resp = client.get("/")
    assert resp.status_code == 200
    assert "MyTube" in resp.text
    print("  / (index.html) -> OK")

    for asset in ["/css/style.css", "/js/api.js", "/js/player.js", "/js/app.js", "/manifest.json", "/sw.js"]:
        r = client.get(asset)
        assert r.status_code == 200, f"Failed to get {asset}"
        print(f"  {asset} -> OK ({len(r.content)} bytes)")

    print("\n=== ALL BACKEND & FRONTEND TESTS PASSED SUCCESSFULLY! ===")

def test_vtt_to_transcript_drops_timings_tags_and_rolling_duplicates():
    vtt = (
        "WEBVTT\n\n"
        "00:00:00.000 --> 00:00:02.000 align:start\n"
        "Hello <c>world</c>\n\n"
        "00:00:02.000 --> 00:00:04.000\n"
        "Hello world\nSecond &amp; last line\n\n"
        "00:00:04.000 --> 00:00:06.000\n"
        "Second &amp; last line\n"
    )
    assert vtt_to_transcript(vtt) == "Hello world\nSecond & last line"


class _FakeResponse:
    def __init__(self, status_code, body=None):
        self.status_code = status_code
        self._body = body or {}

    def json(self):
        return self._body


_GEMINI_OK = {"candidates": [{"content": {"parts": [{"text": "## Notes\n- point"}]}}]}


def test_gemini_call_retries_with_exponential_backoff_then_succeeds(monkeypatch):
    responses = [_FakeResponse(429), _FakeResponse(503), _FakeResponse(200, _GEMINI_OK)]
    sleeps = []
    monkeypatch.setattr(synthesis_service, "GEMINI_API_KEY", "test-key")
    monkeypatch.setattr(synthesis_service.requests, "post", lambda *a, **k: responses.pop(0))
    monkeypatch.setattr(synthesis_service.time, "sleep", sleeps.append)

    assert synthesis_service.call_gemini("transcript") == "## Notes\n- point"
    assert sleeps == [1, 2]


def test_gemini_call_gives_up_after_three_retries_and_does_not_retry_client_errors(monkeypatch):
    calls = []
    sleeps = []
    monkeypatch.setattr(synthesis_service, "GEMINI_API_KEY", "test-key")
    monkeypatch.setattr(synthesis_service.requests, "post", lambda *a, **k: calls.append(1) or _FakeResponse(429))
    monkeypatch.setattr(synthesis_service.time, "sleep", sleeps.append)

    with pytest.raises(synthesis_service.SynthesisError) as exc:
        synthesis_service.call_gemini("transcript")
    assert exc.value.status_code == 503
    assert len(calls) == 4 and sleeps == [1, 2, 4]

    calls.clear()
    monkeypatch.setattr(synthesis_service.requests, "post", lambda *a, **k: calls.append(1) or _FakeResponse(400))
    with pytest.raises(synthesis_service.SynthesisError):
        synthesis_service.call_gemini("transcript")
    assert len(calls) == 1


def _patch_transcript(monkeypatch):
    monkeypatch.setattr(synthesis_service, "fetch_full_transcript", lambda video_id, index: "transcript text")


def test_note_and_chat_are_per_user_and_resynthesis_keeps_chat(temp_db, monkeypatch):
    _patch_transcript(monkeypatch)
    monkeypatch.setattr(synthesis_service, "call_gemini", lambda transcript: "## First")
    synthesis_service.synthesize_subtitle("u1", "vid1", 0, "English")
    monkeypatch.setattr(synthesis_service, "call_gemini_chat", lambda transcript, history, question: "answer")
    synthesis_service.ask_video_question("u1", "vid1", 0, "English", "why?")

    monkeypatch.setattr(synthesis_service, "call_gemini", lambda transcript: "## Second")
    synthesis_service.synthesize_subtitle("u1", "vid1", 0, "English")

    mine = synthesis_service.load_video_ai("u1", "vid1")
    assert mine["note"]["markdown"] == "## Second"
    assert [m["content"] for m in mine["messages"]] == ["why?", "answer"]
    assert synthesis_service.load_video_ai("u2", "vid1") == {"video_id": "vid1", "note": None, "messages": []}


def test_follow_up_sends_only_last_ten_turns_to_gemini_as_user_and_model(temp_db, monkeypatch):
    from backend.ai_chat_store import add_exchange

    _patch_transcript(monkeypatch)
    with get_db() as conn:
        for i in range(8):
            add_exchange(conn.cursor(), "u1", "vid1", "English", f"q{i}", f"a{i}")
        conn.commit()
    sent = {}

    def fake_post(url, json, **kwargs):
        sent.update(json)
        return _FakeResponse(200, {"candidates": [{"content": {"parts": [{"text": "ok"}]}}]})

    monkeypatch.setattr(synthesis_service, "GEMINI_API_KEY", "test-key")
    monkeypatch.setattr(synthesis_service.requests, "post", fake_post)
    synthesis_service.ask_video_question("u1", "vid1", 0, "English", "next?")

    contents = sent["contents"]
    assert len(contents) == 11
    assert contents[0] == {"role": "user", "parts": [{"text": "q3"}]}
    assert contents[1] == {"role": "model", "parts": [{"text": "a3"}]}
    assert contents[-1] == {"role": "user", "parts": [{"text": "<question>\nnext?\n</question>"}]}


def test_transcribe_sends_wav_inline_to_gemini_and_returns_text(temp_db, monkeypatch):
    sent = {}

    def fake_post(url, json, **kwargs):
        sent.update(json)
        return _FakeResponse(200, {"candidates": [{"content": {"parts": [{"text": "xin chào"}]}}]})

    monkeypatch.setattr(synthesis_service, "GEMINI_API_KEY", "test-key")
    monkeypatch.setattr(synthesis_service.requests, "post", fake_post)
    resp = client.post("/api/transcribe", json={"audio": "UklGRg=="}, headers=_create_user("speaker"))

    assert resp.status_code == 200
    assert resp.json() == {"text": "xin chào"}
    assert sent["contents"][0]["parts"][1] == {"inlineData": {"mimeType": "audio/wav", "data": "UklGRg=="}}


def test_transcribe_rejects_invalid_base64_without_calling_gemini(temp_db, monkeypatch):
    monkeypatch.setattr(synthesis_service, "GEMINI_API_KEY", "test-key")
    monkeypatch.setattr(synthesis_service.requests, "post", lambda *a, **k: pytest.fail("Gemini must not be called"))

    resp = client.post("/api/transcribe", json={"audio": "not base64!"}, headers=_create_user("speaker"))
    assert resp.status_code == 400


def test_streamed_youtube_subtitle_is_loaded_from_youtube_not_jellyfin(temp_db, monkeypatch):
    from backend.youtube import live

    _seed_yt_video("yt-vid", YT_ALPHA)
    monkeypatch.setattr(live, "video", lambda video_id: {"subtitles": [{"lang": "vi", "name": "Vietnamese", "auto": False}]})
    requested = []
    monkeypatch.setattr(live, "subtitle_text", lambda video_id, lang, auto: requested.append((video_id, lang, auto)) or "WEBVTT\n\n00:00.000 --> 00:02.000\nXin chào\n")
    monkeypatch.setattr(synthesis_service.jellyfin, "get_clean_subtitle_vtt", lambda *a: pytest.fail("Jellyfin must not be called"))

    assert synthesis_service.fetch_full_transcript("yt-vid", 0) == "Xin chào"
    assert requested == [("yt-vid", "vi", False)]


def test_featured_movie_changes_between_home_loads(temp_db):
    with get_db() as conn:
        for i in range(6):
            conn.execute(
                """INSERT INTO movies (movie_id, title, jellyfin_item_id, backdrop_url, file_status, created_at, updated_at)
                   VALUES (?, ?, ?, 'backdrop.jpg', 'available', '2024-01-01T00:00:00+00:00', '2024-01-01T00:00:00+00:00')""",
                (f"movie-{i}", f"Movie {i}", f"jf-{i}"),
            )
        conn.commit()

    featured_ids = set()
    for seed in range(20):
        random.seed(seed)
        featured_ids.add(MoviesService.get_movies_home("user-1")["featured"]["movie_id"])
    assert len(featured_ids) > 1


def test_movies_home_unwatched_filter_hides_watched_movies(temp_db):
    with get_db() as conn:
        for i in range(3):
            conn.execute(
                """INSERT INTO movies (movie_id, title, jellyfin_item_id, backdrop_url, file_status, created_at, updated_at)
                   VALUES (?, ?, ?, 'backdrop.jpg', 'available', ?, '2024-01-01T00:00:00+00:00')""",
                (f"movie-{i}", f"Movie {i}", f"jf-{i}", f"2024-01-0{i + 1}T00:00:00+00:00"),
            )
        conn.execute(
            """INSERT INTO user_progress (user_id, media_id, media_type, watched, playback_position, updated_at)
               VALUES ('user-1', 'movie-0', 'movie', 1, 0, '2024-01-01T00:00:00+00:00')"""
        )
        conn.commit()

    everything = MoviesService.get_movies_home("user-1")
    assert {m["movie_id"] for m in everything["all_movies"]} == {"movie-0", "movie-1", "movie-2"}

    unwatched = MoviesService.get_movies_home("user-1", filter_type="unwatched")
    assert {m["movie_id"] for m in unwatched["all_movies"]} == {"movie-1", "movie-2"}
    assert {m["movie_id"] for m in unwatched["recently_added"]} == {"movie-1", "movie-2"}
    assert unwatched["featured"]["movie_id"] in {"movie-1", "movie-2"}


if __name__ == "__main__":
    test_api()
