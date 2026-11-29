import base64
import logging
import json
from typing import Dict, Any, List, Tuple

from backend.ai_chat_store import delete_media_ai_data
from backend.database import get_db, now_iso
from backend.jellyfin_client import jellyfin

logger = logging.getLogger("mytube.scanner")

def _remove_missing_items(cursor, table: str, pk_col: str, jellyfin_col: str, media_type: str, present_ids: set) -> int:
    """Delete rows whose Jellyfin item is no longer in the library, along with their watch progress and AI chat."""
    cursor.execute(
        f"SELECT {pk_col}, {jellyfin_col} FROM {table} WHERE {jellyfin_col} IS NOT NULL AND {jellyfin_col} != ''"
    )
    stale = [r[pk_col] for r in cursor.fetchall() if r[jellyfin_col] not in present_ids]
    for pk in stale:
        cursor.execute("DELETE FROM user_progress WHERE media_id = ? AND media_type = ?", (pk, media_type))
        delete_media_ai_data(cursor, pk)
        cursor.execute(f"DELETE FROM {table} WHERE {pk_col} = ?", (pk,))
    if stale:
        logger.info(f"Removed {len(stale)} {table} rows no longer present in Jellyfin.")
    return len(stale)


def scan_and_sync() -> Dict[str, Any]:
    """Sync the Movies and Shows libraries from Jellyfin. YouTube videos and music are not synced: they come from the yt_* tables."""
    logger.info("Starting MyTube library sync (Movies and Shows)...")
    movie_stats = sync_movies()
    show_stats = sync_shows_and_episodes()
    return {**movie_stats, **show_stats}


def sync_movies() -> Dict[str, Any]:
    """Scan and sync Movies library from Jellyfin into SQLite with Base64 thumbnails."""
    logger.info("Scanning Movies library from Jellyfin...")
    try:
        items = jellyfin.get_movie_items()
    except Exception as e:
        logger.error(f"Failed to fetch movies from Jellyfin: {e}")
        return {"synced_movies": 0, "new_movies": 0, "cached_movie_thumbs": 0}

    logger.info(f"Fetched {len(items)} movies from Jellyfin.")
    now = now_iso()
    synced = 0
    new_count = 0
    thumb_tasks: List[Tuple[str, str, str]] = []  # (movie_id, image_type, column_name)

    with get_db() as conn:
        cursor = conn.cursor()
        cursor.execute("SELECT movie_id, file_status, poster_url, backdrop_url FROM movies")
        existing_movies = {row["movie_id"]: dict(row) for row in cursor.fetchall()}

        for item in items:
            movie_id = item["Id"]
            title = item.get("Name") or "Untitled Movie"
            overview = item.get("Overview") or ""
            release_year = item.get("ProductionYear")
            premiere_date = item.get("PremiereDate")
            ticks = item.get("RunTimeTicks") or 0
            duration = round(ticks / 10000000.0, 2)
            genres = json.dumps(item.get("Genres") or [], ensure_ascii=False)
            official_rating = item.get("OfficialRating") or ""
            community_rating = round(float(item.get("CommunityRating") or 0), 1)
            file_path = item.get("Path") or ""

            prev = existing_movies.get(movie_id)
            file_status = "available"
            poster_url = ""
            backdrop_url = ""

            if prev:
                file_status = prev["file_status"]
                poster_url = prev["poster_url"] or ""
                backdrop_url = prev["backdrop_url"] or ""
            else:
                new_count += 1
                # Default to Jellyfin image URLs as initial fallback
                poster_url = jellyfin.get_image_url(movie_id, "Primary", 400, 80)
                if item.get("BackdropImageTags"):
                    backdrop_url = jellyfin.get_image_url(movie_id, "Backdrop/0", 960, 75)

            cursor.execute("""
                INSERT INTO movies (
                    movie_id, title, overview, release_year, premiere_date,
                    duration, genres, official_rating, community_rating,
                    poster_url, backdrop_url, file_path, jellyfin_item_id,
                    file_status, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(movie_id) DO UPDATE SET
                    title = excluded.title,
                    overview = excluded.overview,
                    release_year = excluded.release_year,
                    premiere_date = excluded.premiere_date,
                    duration = excluded.duration,
                    genres = excluded.genres,
                    official_rating = excluded.official_rating,
                    community_rating = excluded.community_rating,
                    poster_url = CASE WHEN movies.poster_url LIKE 'data:image/%' THEN movies.poster_url ELSE excluded.poster_url END,
                    backdrop_url = CASE WHEN movies.backdrop_url LIKE 'data:image/%' THEN movies.backdrop_url ELSE excluded.backdrop_url END,
                    file_path = excluded.file_path,
                    jellyfin_item_id = excluded.jellyfin_item_id,
                    file_status = excluded.file_status,
                    updated_at = excluded.updated_at
            """, (
                movie_id, title, overview, release_year, premiere_date,
                duration, genres, official_rating, community_rating,
                poster_url, backdrop_url, file_path, movie_id,
                file_status, now, now
            ))
            synced += 1

            if not poster_url.startswith("data:image/"):
                thumb_tasks.append((movie_id, "Primary", "poster_url"))
            if not backdrop_url.startswith("data:image/") and item.get("BackdropImageTags"):
                thumb_tasks.append((movie_id, "Backdrop/0", "backdrop_url"))

        removed = 0
        if items:
            removed = _remove_missing_items(cursor, "movies", "movie_id", "jellyfin_item_id", "movie", {item["Id"] for item in items})
        conn.commit()

    cached_thumbs = 0
    if thumb_tasks:
        logger.info(f"Caching {len(thumb_tasks)} movie images to Base64 in SQLite...")
        with get_db() as conn:
            cursor = conn.cursor()
            for mid, img_type, col in thumb_tasks:
                w = 400 if "Primary" in img_type else 960
                q = 80 if "Primary" in img_type else 75
                raw_bytes = jellyfin.get_image_bytes(mid, img_type, w, q)
                if raw_bytes:
                    b64 = "data:image/jpeg;base64," + base64.b64encode(raw_bytes).decode("ascii")
                    cursor.execute(f"UPDATE movies SET {col} = ? WHERE movie_id = ?", (b64, mid))
                    cached_thumbs += 1
            conn.commit()

    logger.info(f"Movies scan complete: {synced} synced ({new_count} new, {removed} removed), {cached_thumbs} Base64 images cached.")
    return {
        "synced_movies": synced,
        "new_movies": new_count,
        "removed_movies": removed,
        "cached_movie_thumbs": cached_thumbs
    }


def sync_shows_and_episodes() -> Dict[str, Any]:
    """Scan and sync Shows and Episodes libraries from Jellyfin into SQLite with Base64 thumbnails."""
    logger.info("Scanning Shows library from Jellyfin...")
    try:
        show_items = jellyfin.get_show_items()
    except Exception as e:
        logger.error(f"Failed to fetch shows from Jellyfin: {e}")
        return {"synced_shows": 0, "new_shows": 0, "synced_episodes": 0, "new_episodes": 0, "cached_show_thumbs": 0}

    logger.info(f"Fetched {len(show_items)} series from Jellyfin.")
    now = now_iso()
    synced_shows = 0
    new_shows = 0
    show_thumb_tasks: List[Tuple[str, str, str]] = []

    with get_db() as conn:
        cursor = conn.cursor()
        cursor.execute("SELECT show_id, poster_url, backdrop_url, file_status FROM shows")
        existing_shows = {row["show_id"]: dict(row) for row in cursor.fetchall()}

        for item in show_items:
            show_id = item["Id"]
            title = item.get("Name") or "Untitled Show"
            overview = item.get("Overview") or ""
            start_year = item.get("ProductionYear")
            status = item.get("Status") or ""
            genres = json.dumps(item.get("Genres") or [], ensure_ascii=False)
            official_rating = item.get("OfficialRating") or ""
            community_rating = round(float(item.get("CommunityRating") or 0), 1)
            file_path = item.get("Path") or ""

            prev = existing_shows.get(show_id)
            file_status = "available"
            poster_url = ""
            backdrop_url = ""

            if prev:
                file_status = prev["file_status"]
                poster_url = prev["poster_url"] or ""
                backdrop_url = prev["backdrop_url"] or ""
            else:
                new_shows += 1
                poster_url = jellyfin.get_image_url(show_id, "Primary", 400, 80)
                if item.get("BackdropImageTags"):
                    backdrop_url = jellyfin.get_image_url(show_id, "Backdrop/0", 960, 75)

            cursor.execute("""
                INSERT INTO shows (
                    show_id, title, overview, start_year, status, genres,
                    official_rating, community_rating, poster_url, backdrop_url,
                    file_path, jellyfin_item_id, file_status, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(show_id) DO UPDATE SET
                    title = excluded.title,
                    overview = excluded.overview,
                    start_year = excluded.start_year,
                    status = excluded.status,
                    genres = excluded.genres,
                    official_rating = excluded.official_rating,
                    community_rating = excluded.community_rating,
                    poster_url = CASE WHEN shows.poster_url LIKE 'data:image/%' THEN shows.poster_url ELSE excluded.poster_url END,
                    backdrop_url = CASE WHEN shows.backdrop_url LIKE 'data:image/%' THEN shows.backdrop_url ELSE excluded.backdrop_url END,
                    file_path = excluded.file_path,
                    jellyfin_item_id = excluded.jellyfin_item_id,
                    file_status = excluded.file_status,
                    updated_at = excluded.updated_at
            """, (
                show_id, title, overview, start_year, status, genres,
                official_rating, community_rating, poster_url, backdrop_url,
                file_path, show_id, file_status, now, now
            ))
            synced_shows += 1

            if not poster_url.startswith("data:image/"):
                show_thumb_tasks.append((show_id, "Primary", "poster_url"))
            if not backdrop_url.startswith("data:image/") and item.get("BackdropImageTags"):
                show_thumb_tasks.append((show_id, "Backdrop/0", "backdrop_url"))

        removed_shows = 0
        if show_items:
            removed_shows = _remove_missing_items(cursor, "shows", "show_id", "jellyfin_item_id", "show", {item["Id"] for item in show_items})
        conn.commit()

    cached_show_thumbs = 0
    if show_thumb_tasks:
        with get_db() as conn:
            cursor = conn.cursor()
            for sid, img_type, col in show_thumb_tasks:
                w = 400 if "Primary" in img_type else 960
                q = 80 if "Primary" in img_type else 75
                raw_bytes = jellyfin.get_image_bytes(sid, img_type, w, q)
                if raw_bytes:
                    b64 = "data:image/jpeg;base64," + base64.b64encode(raw_bytes).decode("ascii")
                    cursor.execute(f"UPDATE shows SET {col} = ? WHERE show_id = ?", (b64, sid))
                    cached_show_thumbs += 1
            conn.commit()

    # Now sync all episodes
    logger.info("Scanning Episodes from Jellyfin...")
    try:
        episode_items = jellyfin.get_episode_items()
    except Exception as e:
        logger.error(f"Failed to fetch episodes from Jellyfin: {e}")
        return {
            "synced_shows": synced_shows,
            "new_shows": new_shows,
            "removed_shows": removed_shows,
            "synced_episodes": 0,
            "new_episodes": 0,
            "cached_show_thumbs": cached_show_thumbs
        }

    logger.info(f"Fetched {len(episode_items)} episodes from Jellyfin.")
    synced_episodes = 0
    new_episodes = 0
    episode_thumb_tasks: List[str] = []  # episode_ids needing thumbnails

    with get_db() as conn:
        cursor = conn.cursor()
        cursor.execute("SELECT episode_id, file_status, thumbnail_url FROM episodes")
        existing_episodes = {row["episode_id"]: dict(row) for row in cursor.fetchall()}

        for item in episode_items:
            episode_id = item["Id"]
            show_id = item.get("SeriesId") or ""
            show_name = item.get("SeriesName") or "Unknown Show"
            season_id = item.get("SeasonId") or ""
            season_name = item.get("SeasonName") or "Season 1"
            season_number = item.get("ParentIndexNumber") if item.get("ParentIndexNumber") is not None else 1
            episode_number = item.get("IndexNumber") if item.get("IndexNumber") is not None else 1
            title = item.get("Name") or f"Episode {episode_number}"
            overview = item.get("Overview") or ""
            premiere_date = item.get("PremiereDate")
            ticks = item.get("RunTimeTicks") or 0
            duration = round(ticks / 10000000.0, 2)
            file_path = item.get("Path") or ""

            prev = existing_episodes.get(episode_id)
            file_status = "available"
            thumbnail_url = ""

            if prev:
                file_status = prev["file_status"]
                thumbnail_url = prev["thumbnail_url"] or ""
            else:
                new_episodes += 1
                thumbnail_url = jellyfin.get_image_url(episode_id, "Primary", 480, 75)

            cursor.execute("""
                INSERT INTO episodes (
                    episode_id, show_id, show_name, season_id, season_name,
                    season_number, episode_number, title, overview, premiere_date,
                    duration, thumbnail_url, file_path, jellyfin_item_id,
                    file_status, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(episode_id) DO UPDATE SET
                    show_id = excluded.show_id,
                    show_name = excluded.show_name,
                    season_id = excluded.season_id,
                    season_name = excluded.season_name,
                    season_number = excluded.season_number,
                    episode_number = excluded.episode_number,
                    title = excluded.title,
                    overview = excluded.overview,
                    premiere_date = excluded.premiere_date,
                    duration = excluded.duration,
                    thumbnail_url = CASE WHEN episodes.thumbnail_url LIKE 'data:image/%' THEN episodes.thumbnail_url ELSE excluded.thumbnail_url END,
                    file_path = excluded.file_path,
                    jellyfin_item_id = excluded.jellyfin_item_id,
                    file_status = excluded.file_status,
                    updated_at = excluded.updated_at
            """, (
                episode_id, show_id, show_name, season_id, season_name,
                season_number, episode_number, title, overview, premiere_date,
                duration, thumbnail_url, file_path, episode_id,
                file_status, now, now
            ))
            synced_episodes += 1

            if not thumbnail_url.startswith("data:image/"):
                episode_thumb_tasks.append(episode_id)

        removed_episodes = 0
        if episode_items:
            removed_episodes = _remove_missing_items(cursor, "episodes", "episode_id", "jellyfin_item_id", "episode", {item["Id"] for item in episode_items})
        conn.commit()

    cached_ep_thumbs = 0
    if episode_thumb_tasks:
        logger.info(f"Caching {len(episode_thumb_tasks)} episode screenshots to Base64 in SQLite...")
        with get_db() as conn:
            cursor = conn.cursor()
            for epid in episode_thumb_tasks:
                raw_bytes = jellyfin.get_image_bytes(epid, "Primary", 480, 75)
                if raw_bytes:
                    b64 = "data:image/jpeg;base64," + base64.b64encode(raw_bytes).decode("ascii")
                    cursor.execute("UPDATE episodes SET thumbnail_url = ? WHERE episode_id = ?", (b64, epid))
                    cached_ep_thumbs += 1
            conn.commit()

    logger.info(
        f"Shows & Episodes scan complete: {synced_shows} series ({new_shows} new, {removed_shows} removed), "
        f"{synced_episodes} episodes ({new_episodes} new, {removed_episodes} removed), {cached_show_thumbs + cached_ep_thumbs} Base64 thumbnails cached."
    )
    return {
        "synced_shows": synced_shows,
        "new_shows": new_shows,
        "removed_shows": removed_shows,
        "synced_episodes": synced_episodes,
        "new_episodes": new_episodes,
        "removed_episodes": removed_episodes,
        "cached_show_thumbs": cached_show_thumbs + cached_ep_thumbs
    }
