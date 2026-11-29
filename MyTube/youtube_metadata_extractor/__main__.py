"""
Sync YouTube metadata for every subscribed channel and playlist into the MyTube DB.

Run from the MyTube directory:
    python -m youtube_metadata_extractor            # loop every 2 hours
    python -m youtube_metadata_extractor --once     # single run and exit
"""

import argparse
import logging
import signal
import sys
import time

from backend.database import get_db, init_db, now_iso
from backend.youtube import live

logger = logging.getLogger("youtube_metadata_extractor")

DEFAULT_INTERVAL_HOURS = 2.0
DEFAULT_CHANNEL_VIDEOS = 30
DEFAULT_PLAYLIST_ITEMS = 200
DEFAULT_DETAIL_FETCHES = 100

# YouTube serves the Vietnamese title when one exists and falls back to the original title otherwise.
PREFERRED_LANG_OPTS = {"extractor_args": {"youtube": {"lang": ["vi"]}}}

_running = True


class _DetailBudget:
    """Caps per-video detail requests per run, since each one is a full yt-dlp extraction."""

    def __init__(self, total: int):
        self.left = total

    def take(self) -> bool:
        if self.left <= 0:
            return False
        self.left -= 1
        return True


def handle_signal(signum, frame):
    global _running
    logger.info("Received signal %s. Stopping after the current source.", signum)
    _running = False


def _upload_date(value: str | None) -> str | None:
    """Convert yt-dlp's YYYYMMDD to ISO, matching the scanner's videos.upload_date."""
    if value and len(value) == 8 and value.isdigit():
        return f"{value[:4]}-{value[4:6]}-{value[6:]}"
    return None


def _fetch_detail(video_id: str) -> dict:
    info = live._extract(f"https://www.youtube.com/watch?v={video_id}", noplaylist=True, **PREFERRED_LANG_OPTS)
    return {
        "title": info.get("title"),
        "upload_date": _upload_date(info.get("upload_date")),
        "description": info.get("description"),
        "duration": info.get("duration"),
        "view_count": info.get("view_count"),
    }


def _needs_detail(conn, video_id: str) -> bool:
    row = conn.execute("SELECT upload_date FROM yt_videos WHERE video_id = ?", (video_id,)).fetchone()
    return row is None or row["upload_date"] is None


# yt-dlp calls run in _prepare_entry, before any INSERT, so the SQLite write lock is never held during network I/O.
def _prepare_entry(conn, entry: dict, budget: _DetailBudget, now: str, channel_hint: tuple[str, str] | None = None) -> tuple | None:
    card = live._flat_card(entry)
    if card is None:
        return None
    video_id = card["id"]
    meta = {
        "upload_date": _upload_date(entry.get("upload_date")),
        "description": entry.get("description"),
        "duration": card["duration"],
        "view_count": card["views"],
    }
    if meta["upload_date"] is None and _needs_detail(conn, video_id) and budget.take():
        try:
            detail = _fetch_detail(video_id)
            meta.update({k: v for k, v in detail.items() if v is not None})
        except Exception as exc:
            logger.warning("Detail fetch failed for video %s: %s", video_id, exc)

    if not (card.get("title") or meta.get("title")):
        # Removed or private entries have no title; leave them out so playlists and channels never list them.
        return None

    channel_id, channel_name = channel_hint or (None, None)
    return (
        video_id,
        card.get("channel_id") or channel_id,
        card.get("channel") or channel_name,
        card.get("title") or meta.get("title"),
        meta.get("description") or "",
        meta.get("upload_date"),
        meta.get("duration") or 0,
        card["thumbnail"],
        meta.get("view_count"),
        now,
        now,
    )


def _write_entry(conn, values: tuple) -> str:
    conn.execute("""
        INSERT INTO yt_videos (video_id, channel_id, channel_name, title, description, upload_date, duration,
                               thumbnail_url, view_count, last_seen_at, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(video_id) DO UPDATE SET
            channel_id = COALESCE(excluded.channel_id, yt_videos.channel_id),
            channel_name = COALESCE(excluded.channel_name, yt_videos.channel_name),
            title = COALESCE(NULLIF(excluded.title, excluded.video_id), yt_videos.title),
            description = COALESCE(NULLIF(excluded.description, ''), yt_videos.description),
            upload_date = COALESCE(excluded.upload_date, yt_videos.upload_date),
            duration = CASE WHEN excluded.duration > 0 THEN excluded.duration ELSE yt_videos.duration END,
            thumbnail_url = COALESCE(excluded.thumbnail_url, yt_videos.thumbnail_url),
            view_count = COALESCE(excluded.view_count, yt_videos.view_count),
            last_seen_at = excluded.last_seen_at
    """, values)
    return values[0]


def _sync_channel(conn, channel_id: str, videos_limit: int, budget: _DetailBudget, now: str) -> int:
    info = live._extract(
        f"{live._channel_base(channel_id)}/videos", extract_flat=True, playlistend=videos_limit, **PREFERRED_LANG_OPTS
    )
    name = info.get("channel") or info.get("uploader")
    rows = [
        values
        for values in (
            _prepare_entry(conn, entry or {}, budget, now, (channel_id, name or channel_id))
            for entry in info.get("entries") or []
        )
        if values
    ]

    conn.execute("""
        INSERT INTO yt_channels (channel_id, name, url, created_at, last_synced_at)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(channel_id) DO UPDATE SET
            name = COALESCE(NULLIF(excluded.name, excluded.channel_id), yt_channels.name),
            last_synced_at = excluded.last_synced_at
    """, (channel_id, name or channel_id, f"https://www.youtube.com/channel/{channel_id}", now, now))
    for values in rows:
        _write_entry(conn, values)
    return len(rows)


def _sync_playlist(conn, playlist_id: str, items_limit: int, budget: _DetailBudget, now: str) -> int:
    info = live._extract(
        live.playlist_url(playlist_id), extract_flat=True, playlistend=items_limit, **PREFERRED_LANG_OPTS
    )
    thumbnails = info.get("thumbnails") or []
    rows = []
    seen = set()
    for entry in info.get("entries") or []:
        values = _prepare_entry(conn, entry or {}, budget, now)
        if values and values[0] not in seen:
            seen.add(values[0])
            rows.append(values)

    conn.execute("""
        INSERT INTO yt_playlists (playlist_id, title, channel_name, url, thumbnail_url, video_count, last_synced_at, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(playlist_id) DO UPDATE SET
            title = COALESCE(NULLIF(excluded.title, excluded.playlist_id), yt_playlists.title),
            channel_name = COALESCE(excluded.channel_name, yt_playlists.channel_name),
            thumbnail_url = COALESCE(excluded.thumbnail_url, yt_playlists.thumbnail_url),
            video_count = excluded.video_count,
            last_synced_at = excluded.last_synced_at
    """, (
        playlist_id,
        info.get("title") or playlist_id,
        info.get("channel") or info.get("uploader"),
        live.playlist_url(playlist_id),
        thumbnails[-1].get("url") if thumbnails else None,
        info.get("playlist_count") or len(info.get("entries") or []),
        now,
        now,
    ))

    for values in rows:
        _write_entry(conn, values)

    conn.execute("DELETE FROM yt_playlist_items WHERE playlist_id = ?", (playlist_id,))
    conn.executemany(
        "INSERT INTO yt_playlist_items (playlist_id, video_id, position) VALUES (?, ?, ?)",
        [(playlist_id, values[0], position) for position, values in enumerate(rows)],
    )
    return len(rows)


def run_once(channel_videos: int, playlist_items: int, detail_fetches: int) -> dict:
    init_db()
    now = now_iso()
    budget = _DetailBudget(detail_fetches)
    stats = {"channels": 0, "playlists": 0, "failed": 0, "videos": 0}
    with get_db() as conn:
        sources = conn.execute(
            "SELECT DISTINCT kind, source_id FROM user_yt_subscriptions ORDER BY kind, source_id"
        ).fetchall()

    for row in sources:
        if not _running:
            break
        kind, source_id = row["kind"], row["source_id"]
        with get_db() as conn:
            try:
                if kind == "channel":
                    count = _sync_channel(conn, source_id, channel_videos, budget, now)
                else:
                    count = _sync_playlist(conn, source_id, playlist_items, budget, now)
                conn.commit()
                stats["channels" if kind == "channel" else "playlists"] += 1
                stats["videos"] += count
                logger.info("Synced %s %s: %d videos", kind, source_id, count)
            except Exception as exc:
                conn.rollback()
                stats["failed"] += 1
                logger.error("Failed to sync %s %s: %s", kind, source_id, exc)

    logger.info(
        "Run finished: %d channels, %d playlists, %d videos, %d failed, %d detail fetches left unused",
        stats["channels"], stats["playlists"], stats["videos"], stats["failed"], budget.left,
    )
    return stats


def _sleep_interval(seconds: float) -> None:
    deadline = time.time() + seconds
    while _running and time.time() < deadline:
        time.sleep(min(1.0, max(0.0, deadline - time.time())))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Sync YouTube metadata for MyTube subscriptions")
    parser.add_argument(
        "--interval", "-i", type=float, default=DEFAULT_INTERVAL_HOURS,
        help="Hours between runs (default: 2.0)",
    )
    parser.add_argument("--once", action="store_true", help="Run a single sync and exit")
    parser.add_argument(
        "--channel-videos", type=int, default=DEFAULT_CHANNEL_VIDEOS,
        help="Latest videos to read per channel (default: 30)",
    )
    parser.add_argument(
        "--playlist-items", type=int, default=DEFAULT_PLAYLIST_ITEMS,
        help="Maximum items to read per playlist (default: 200)",
    )
    parser.add_argument(
        "--detail-fetches", type=int, default=DEFAULT_DETAIL_FETCHES,
        help="Per-video detail requests allowed per run, for videos missing upload_date (default: 100)",
    )
    args = parser.parse_args(argv)

    logging.basicConfig(level=logging.INFO, format="%(asctime)s [%(levelname)s] %(message)s", stream=sys.stdout)

    if args.once:
        run_once(args.channel_videos, args.playlist_items, args.detail_fetches)
        return 0

    signal.signal(signal.SIGINT, handle_signal)
    signal.signal(signal.SIGTERM, handle_signal)
    interval_seconds = max(60.0, args.interval * 3600)
    logger.info("YouTube metadata extractor started. Interval: %.2f hours.", interval_seconds / 3600)

    iteration = 0
    while _running:
        iteration += 1
        logger.info("=== Iteration #%d start ===", iteration)
        try:
            run_once(args.channel_videos, args.playlist_items, args.detail_fetches)
        except Exception as exc:
            logger.error("Unexpected error in iteration #%d: %s", iteration, exc, exc_info=True)
        if not _running:
            break
        logger.info("=== Iteration #%d complete. Sleeping %.2f hours ===", iteration, interval_seconds / 3600)
        _sleep_interval(interval_seconds)

    logger.info("YouTube metadata extractor stopped.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
