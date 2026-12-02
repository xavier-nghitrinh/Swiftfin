import sqlite3
import logging
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path
from backend.config import DB_PATH

logger = logging.getLogger("mytube.database")

def init_db():
    logger.info("Initializing SQLite database at: %s", DB_PATH)
    Path(DB_PATH).parent.mkdir(parents=True, exist_ok=True)
    with get_db() as conn:
        cursor = conn.cursor()
        # One transaction so schema creation is all-or-nothing
        cursor.execute("BEGIN")

        # Multi-user tables
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS users (
                user_id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                created_at TEXT NOT NULL
            )
        """)
        cursor.execute("CREATE UNIQUE INDEX IF NOT EXISTS idx_users_name ON users (lower(name))")
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS user_progress (
                user_id TEXT,
                media_id TEXT,
                media_type TEXT,
                watched INTEGER DEFAULT 0,
                watched_at TEXT,
                playback_position REAL DEFAULT 0,
                updated_at TEXT NOT NULL,
                PRIMARY KEY (user_id, media_id)
            )
        """)

        # YouTube metadata (streamed via the backend, no local file). Owned by youtube_metadata_extractor.
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS yt_channels (
                channel_id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                url TEXT,
                thumbnail_url TEXT,
                last_synced_at TEXT,
                created_at TEXT NOT NULL
            )
        """)
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS yt_playlists (
                playlist_id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                channel_name TEXT,
                url TEXT,
                thumbnail_url TEXT,
                video_count INTEGER DEFAULT 0,
                last_synced_at TEXT,
                created_at TEXT NOT NULL
            )
        """)
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS yt_videos (
                video_id TEXT PRIMARY KEY,
                channel_id TEXT,
                channel_name TEXT,
                title TEXT NOT NULL,
                description TEXT DEFAULT '',
                upload_date TEXT,
                duration REAL DEFAULT 0,
                thumbnail_url TEXT,
                view_count INTEGER,
                last_seen_at TEXT NOT NULL,
                created_at TEXT NOT NULL
            )
        """)
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_yt_videos_channel ON yt_videos (channel_id, upload_date DESC)")
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS yt_playlist_items (
                playlist_id TEXT,
                video_id TEXT,
                position INTEGER DEFAULT 0,
                PRIMARY KEY (playlist_id, video_id)
            )
        """)
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS user_yt_subscriptions (
                user_id TEXT,
                kind TEXT NOT NULL CHECK (kind IN ('channel', 'playlist')),
                source_id TEXT,
                created_at TEXT NOT NULL,
                PRIMARY KEY (user_id, kind, source_id)
            )
        """)
        # Home-feed filter per user and channel. keyword is '|'-separated (OR); lengths are in minutes.
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS user_yt_channel_filters (
                user_id TEXT NOT NULL,
                channel_id TEXT NOT NULL,
                keyword TEXT,
                min_minutes REAL,
                max_minutes REAL,
                min_views INTEGER,
                updated_at TEXT NOT NULL,
                PRIMARY KEY (user_id, channel_id)
            )
        """)

        # Movies table
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS movies (
                movie_id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                overview TEXT DEFAULT '',
                release_year INTEGER,
                premiere_date TEXT,
                duration REAL DEFAULT 0,
                genres TEXT DEFAULT '[]',
                official_rating TEXT DEFAULT '',
                community_rating REAL DEFAULT 0,
                poster_url TEXT DEFAULT '',
                backdrop_url TEXT DEFAULT '',
                file_path TEXT,
                jellyfin_item_id TEXT NOT NULL,
                watched INTEGER DEFAULT 0,
                watched_at TEXT,
                playback_position REAL DEFAULT 0,
                file_status TEXT DEFAULT 'available',
                trash_at TEXT,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            )
        """)
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_movies_watched ON movies (watched)")
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_movies_year ON movies (release_year DESC)")
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_movies_status ON movies (file_status)")
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_movies_jellyfin ON movies (jellyfin_item_id)")

        # Shows (Series) table
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS shows (
                show_id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                overview TEXT DEFAULT '',
                start_year INTEGER,
                status TEXT DEFAULT '',
                genres TEXT DEFAULT '[]',
                official_rating TEXT DEFAULT '',
                community_rating REAL DEFAULT 0,
                poster_url TEXT DEFAULT '',
                backdrop_url TEXT DEFAULT '',
                file_path TEXT,
                jellyfin_item_id TEXT NOT NULL,
                file_status TEXT DEFAULT 'available',
                trash_at TEXT,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            )
        """)
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_shows_status ON shows (file_status)")
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_shows_jellyfin ON shows (jellyfin_item_id)")

        # Episodes table
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS episodes (
                episode_id TEXT PRIMARY KEY,
                show_id TEXT NOT NULL,
                show_name TEXT NOT NULL,
                season_id TEXT,
                season_name TEXT DEFAULT 'Season 1',
                season_number INTEGER DEFAULT 1,
                episode_number INTEGER DEFAULT 1,
                title TEXT NOT NULL,
                overview TEXT DEFAULT '',
                premiere_date TEXT,
                duration REAL DEFAULT 0,
                thumbnail_url TEXT DEFAULT '',
                file_path TEXT,
                jellyfin_item_id TEXT NOT NULL,
                watched INTEGER DEFAULT 0,
                watched_at TEXT,
                playback_position REAL DEFAULT 0,
                file_status TEXT DEFAULT 'available',
                trash_at TEXT,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                FOREIGN KEY (show_id) REFERENCES shows(show_id)
            )
        """)
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_episodes_show ON episodes (show_id, season_number, episode_number)")
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_episodes_watched ON episodes (watched)")
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_episodes_jellyfin ON episodes (jellyfin_item_id)")
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_episodes_status ON episodes (file_status)")

        # Per-user music state: favorites and play history (drives recently played and forgotten shelves)
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS user_music (
                user_id TEXT NOT NULL,
                track_id TEXT NOT NULL,
                favorite INTEGER DEFAULT 0,
                favorited_at TEXT,
                play_count INTEGER DEFAULT 0,
                last_played_at TEXT,
                PRIMARY KEY (user_id, track_id)
            )
        """)

        cursor.execute("""
            CREATE TABLE IF NOT EXISTS music_playlists (
                playlist_id TEXT PRIMARY KEY,
                user_id TEXT NOT NULL,
                name TEXT NOT NULL,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            )
        """)
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_music_playlists_user ON music_playlists (user_id)")

        # item_id keeps the same track addable more than once to a playlist
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS music_playlist_items (
                item_id INTEGER PRIMARY KEY AUTOINCREMENT,
                playlist_id TEXT NOT NULL,
                track_id TEXT NOT NULL,
                added_at TEXT NOT NULL
            )
        """)
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_music_playlist_items ON music_playlist_items (playlist_id, item_id)")

        # Per-user AI synthesis note (one per user and media item) and the Q&A chat history for that item
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS user_ai_notes (
                user_id TEXT NOT NULL,
                media_id TEXT NOT NULL,
                subtitle_label TEXT DEFAULT '',
                markdown TEXT NOT NULL,
                created_at TEXT NOT NULL,
                PRIMARY KEY (user_id, media_id)
            )
        """)
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS user_ai_messages (
                message_id INTEGER PRIMARY KEY AUTOINCREMENT,
                user_id TEXT NOT NULL,
                media_id TEXT NOT NULL,
                role TEXT NOT NULL,
                content TEXT NOT NULL,
                subtitle_label TEXT DEFAULT '',
                created_at TEXT NOT NULL
            )
        """)
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_user_ai_messages_chat ON user_ai_messages (user_id, media_id, message_id)")
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_user_ai_messages_media ON user_ai_messages (media_id)")

        # Lyrics are shared by every user for a track. source is 'lrclib' or 'ai'; payload is JSON {lines} | {instrumental}; static-text LRCLIB results are never stored
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS track_lyrics (
                track_id TEXT PRIMARY KEY,
                source TEXT NOT NULL,
                payload TEXT NOT NULL,
                created_at TEXT NOT NULL
            )
        """)

        # Translation of a track's lyrics, shared like the lyrics. payload is JSON {language, required, mode, lines}; mode is 'none' (no translation needed), 'vi', or 'pinyin_vi'
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS track_lyrics_translations (
                track_id TEXT PRIMARY KEY,
                payload TEXT NOT NULL,
                created_at TEXT NOT NULL
            )
        """)

        conn.commit()

@contextmanager
def get_db():
    conn = sqlite3.connect(DB_PATH, timeout=30)
    conn.row_factory = sqlite3.Row
    conn.create_function("yt_keyword_match", 2, keyword_matches, deterministic=True)
    try:
        yield conn
    finally:
        conn.close()

def keyword_matches(title, keyword) -> bool:
    """True when any '|'-separated term appears in the title, case-insensitively (OR semantics)."""
    if not title or not keyword:
        return False
    lowered = title.lower()
    return any(term and term in lowered for term in keyword.lower().split("|"))

def find_media_item(cursor, media_id: str):
    """
    Search for a media item by ID across movies, episodes, and streamed YouTube metadata (yt_videos).
    Returns tuple: (item_dict, media_type) or (None, None).
    """
    # 1. Check movies
    cursor.execute("SELECT * FROM movies WHERE movie_id = ?", (media_id,))
    row = cursor.fetchone()
    if row:
        d = dict(row)
        d["media_type"] = "movie"
        d["video_id"] = d["movie_id"]
        d["channel_name"] = str(d.get("release_year") or "Movie")
        d["channel_id"] = "movies"
        d["channel_thumbnail_url"] = ""
        d["thumbnail_url"] = d.get("backdrop_url") or d.get("poster_url") or ""
        return d, "movie"

    # 2. Check episodes
    cursor.execute("SELECT * FROM episodes WHERE episode_id = ?", (media_id,))
    row = cursor.fetchone()
    if row:
        d = dict(row)
        d["media_type"] = "episode"
        d["video_id"] = d["episode_id"]
        d["channel_name"] = d["show_name"]
        d["channel_id"] = d["show_id"]
        d["channel_thumbnail_url"] = ""
        return d, "episode"

    # 3. Check streamed YouTube metadata (no local file, no Jellyfin item)
    cursor.execute("""
        SELECT v.*, COALESCE(c.thumbnail_url, '') AS channel_thumbnail_url
        FROM yt_videos v
        LEFT JOIN yt_channels c ON v.channel_id = c.channel_id
        WHERE v.video_id = ?
    """, (media_id,))
    row = cursor.fetchone()
    if row:
        d = dict(row)
        d["media_type"] = "youtube"
        d["jellyfin_item_id"] = None
        return d, "youtube"

    return None, None

def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()
