import re
from typing import Any, Dict, List, Optional

from fastapi import HTTPException

from backend.database import get_db, now_iso
from backend.youtube import live
from youtube_metadata_extractor import __main__ as extractor

KINDS = ("channel", "playlist")
CHANNEL_ID = re.compile(r"UC[\w-]{22}")
PLAYLIST_ID = re.compile(r"[\w-]{2,64}")


def validate_kind(kind: str) -> None:
    if kind not in KINDS:
        raise HTTPException(status_code=400, detail="kind must be 'channel' or 'playlist'")


def validate_source(kind: str, source_id: str) -> None:
    validate_kind(kind)
    pattern = CHANNEL_ID if kind == "channel" else PLAYLIST_ID
    if not pattern.fullmatch(source_id):
        raise HTTPException(status_code=400, detail=f"Invalid {kind} id")


def list_subscriptions(user_id: str) -> List[Dict[str, Any]]:
    with get_db() as conn:
        rows = conn.execute("""
            SELECT s.kind, s.source_id, s.created_at,
                   CASE WHEN s.kind = 'channel' THEN c.name ELSE p.title END AS title,
                   CASE WHEN s.kind = 'channel' THEN c.thumbnail_url ELSE p.thumbnail_url END AS thumbnail_url,
                   CASE WHEN s.kind = 'channel' THEN c.name ELSE p.channel_name END AS channel_name
            FROM user_yt_subscriptions s
            LEFT JOIN yt_channels c ON s.kind = 'channel' AND c.channel_id = s.source_id
            LEFT JOIN yt_playlists p ON s.kind = 'playlist' AND p.playlist_id = s.source_id
            WHERE s.user_id = ?
            ORDER BY s.created_at DESC
        """, (user_id,)).fetchall()
    return [dict(row) for row in rows]


def subscribe(
    user_id: str,
    kind: str,
    source_id: str,
    title: Optional[str] = None,
    thumbnail_url: Optional[str] = None,
    channel_name: Optional[str] = None,
) -> None:
    validate_source(kind, source_id)
    now = now_iso()
    if kind == "playlist":
        with get_db() as conn:
            extractor._sync_playlist(conn, source_id, extractor.DEFAULT_PLAYLIST_ITEMS, extractor._DetailBudget(0), now)
            conn.commit()
    with get_db() as conn:
        cursor = conn.cursor()
        if kind == "channel":
            cursor.execute("""
                INSERT INTO yt_channels (channel_id, name, url, thumbnail_url, created_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(channel_id) DO UPDATE SET
                    name = COALESCE(NULLIF(excluded.name, excluded.channel_id), yt_channels.name),
                    thumbnail_url = COALESCE(excluded.thumbnail_url, yt_channels.thumbnail_url)
            """, (source_id, title or source_id, f"https://www.youtube.com/channel/{source_id}", thumbnail_url, now))
        else:
            cursor.execute("""
                INSERT INTO yt_playlists (playlist_id, title, channel_name, url, thumbnail_url, created_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(playlist_id) DO UPDATE SET
                    title = COALESCE(NULLIF(excluded.title, excluded.playlist_id), yt_playlists.title),
                    channel_name = COALESCE(excluded.channel_name, yt_playlists.channel_name),
                    thumbnail_url = COALESCE(excluded.thumbnail_url, yt_playlists.thumbnail_url)
            """, (source_id, title or source_id, channel_name, f"https://www.youtube.com/playlist?list={source_id}", thumbnail_url, now))
        cursor.execute(
            "INSERT OR IGNORE INTO user_yt_subscriptions (user_id, kind, source_id, created_at) VALUES (?, ?, ?, ?)",
            (user_id, kind, source_id, now),
        )
        conn.commit()


def sync_playlist(user_id: str, source_id: str) -> int:
    validate_source("playlist", source_id)
    with get_db() as conn:
        subscribed = conn.execute(
            "SELECT 1 FROM user_yt_subscriptions WHERE user_id = ? AND kind = 'playlist' AND source_id = ?",
            (user_id, source_id),
        ).fetchone()
    if not subscribed:
        raise HTTPException(status_code=404, detail="Playlist is not in Music")
    with get_db() as conn:
        count = extractor._sync_playlist(conn, source_id, extractor.DEFAULT_PLAYLIST_ITEMS, extractor._DetailBudget(0), now_iso())
        conn.commit()
    return count


def ensure_video_stored(video_id: str) -> None:
    """Store one YouTube video's metadata so it can join a playlist. Videos already stored are left alone."""
    live.check_ids(video_id)
    with get_db() as conn:
        if conn.execute("SELECT 1 FROM yt_videos WHERE video_id = ?", (video_id,)).fetchone():
            return
    info = live._extract(f"https://www.youtube.com/watch?v={video_id}", noplaylist=True, **extractor.PREFERRED_LANG_OPTS)
    if not info.get("id") or not info.get("title"):
        raise HTTPException(status_code=404, detail="Video not found")
    now = now_iso()
    with get_db() as conn:
        extractor._write_entry(conn, (
            video_id,
            info.get("channel_id"),
            info.get("channel") or info.get("uploader"),
            info["title"],
            info.get("description") or "",
            extractor._upload_date(info.get("upload_date")),
            info.get("duration") or 0,
            info.get("thumbnail"),
            info.get("view_count"),
            now,
            now,
        ))
        conn.commit()


def unsubscribe(user_id: str, kind: str, source_id: str) -> None:
    validate_kind(kind)
    with get_db() as conn:
        conn.execute(
            "DELETE FROM user_yt_subscriptions WHERE user_id = ? AND kind = ? AND source_id = ?",
            (user_id, kind, source_id),
        )
        conn.commit()
