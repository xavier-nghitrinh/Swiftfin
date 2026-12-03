from typing import List, Dict, Any
from backend.database import get_db, now_iso

# Joins the requesting user's watch state for YouTube videos; binds user_id first.
YOUTUBE_PROGRESS_JOIN = "LEFT JOIN user_progress p ON p.media_id = v.video_id AND p.user_id = ? AND p.media_type = 'youtube'"

YT_VIDEO_LIST_COLUMNS = """
                    v.video_id, v.channel_id, v.channel_name, v.title, v.description,
                    v.upload_date, v.duration, v.thumbnail_url, v.view_count, NULL AS jellyfin_item_id,
                    COALESCE(p.watched, 0) AS watched, p.watched_at,
                    COALESCE(p.playback_position, 0) AS playback_position, 'available' AS file_status,
                    COALESCE(c.thumbnail_url, '') AS channel_thumbnail_url, 'youtube' AS media_type
"""

# Joins the requesting user's home-feed filter for the video's channel; binds user_id.
CHANNEL_FILTER_JOIN = "LEFT JOIN user_yt_channel_filters f ON f.user_id = ? AND f.channel_id = v.channel_id"

# A video passes when its channel has no filter, or it meets every criterion that is set.
CHANNEL_FILTER_PASSES = """(f.channel_id IS NULL OR (
    (f.keyword IS NULL OR yt_keyword_match(v.title, f.keyword))
    AND (f.min_minutes IS NULL OR v.duration >= f.min_minutes * 60)
    AND (f.max_minutes IS NULL OR v.duration <= f.max_minutes * 60)
    AND (f.min_views IS NULL OR COALESCE(v.view_count, 0) >= f.min_views)
))"""

FILTER_FIELDS = ("keyword", "min_minutes", "max_minutes", "min_views")

class FeedService:
    @staticmethod
    def _paginated_videos(
        cursor,
        user_id: str,
        where_clauses: List[str],
        params: List[Any],
        limit: int,
        offset: int,
    ) -> Dict[str, Any]:
        where_sql = " AND ".join(where_clauses)
        joins = f"{YOUTUBE_PROGRESS_JOIN} {CHANNEL_FILTER_JOIN}"
        join_params = [user_id, user_id]

        cursor.execute(
            f"SELECT COUNT(*) FROM yt_videos v {joins} WHERE {where_sql}",
            join_params + params,
        )
        total = cursor.fetchone()[0]

        query = f"""
                SELECT {YT_VIDEO_LIST_COLUMNS}
                FROM yt_videos v
                LEFT JOIN yt_channels c ON v.channel_id = c.channel_id
                {joins}
                WHERE {where_sql}
                ORDER BY v.upload_date DESC, v.video_id DESC
                LIMIT ? OFFSET ?
            """
        cursor.execute(query, join_params + params + [limit, offset])
        rows = [dict(row) for row in cursor.fetchall()]

        return {
            "items": rows,
            "total": total,
            "limit": limit,
            "offset": offset,
            "has_more": (offset + len(rows)) < total
        }

    @staticmethod
    def get_home_feed(user_id: str, limit: int = 50, offset: int = 0, unplayed_only: bool = True) -> Dict[str, Any]:
        """Fetch the user's subscription feed: latest YouTube videos from subscribed channels and playlists, after per-channel filters."""
        with get_db() as conn:
            cursor = conn.cursor()
            where_clauses = [
                """(v.channel_id IN (
                        SELECT source_id FROM user_yt_subscriptions WHERE user_id = ? AND kind = 'channel'
                    )
                    OR v.video_id IN (
                        SELECT i.video_id FROM yt_playlist_items i
                        JOIN user_yt_subscriptions s ON s.source_id = i.playlist_id AND s.kind = 'playlist'
                        WHERE s.user_id = ?
                    ))""",
                CHANNEL_FILTER_PASSES,
            ]
            params: List[Any] = [user_id, user_id]
            if unplayed_only:
                where_clauses.append("COALESCE(p.watched, 0) = 0")
            return FeedService._paginated_videos(
                cursor,
                user_id,
                where_clauses,
                params,
                limit,
                offset,
            )

    @staticmethod
    def get_continue_watching(user_id: str, limit: int = 10, mode: str = "in_progress") -> Dict[str, Any]:
        """Most recently played YouTube videos: started but unfinished (in_progress), or every played one (recent)."""
        condition = (
            "p.watched = 0 AND p.playback_position > 0"
            if mode == "in_progress"
            else "(p.watched = 1 OR p.playback_position > 0)"
        )
        with get_db() as conn:
            cursor = conn.cursor()
            cursor.execute(f"""
                SELECT {YT_VIDEO_LIST_COLUMNS}
                FROM user_progress p
                JOIN yt_videos v ON v.video_id = p.media_id
                LEFT JOIN yt_channels c ON v.channel_id = c.channel_id
                WHERE p.user_id = ? AND p.media_type = 'youtube' AND {condition}
                ORDER BY p.updated_at DESC
                LIMIT ?
            """, (user_id, limit))
            return {"items": [dict(row) for row in cursor.fetchall()]}

    @staticmethod
    def get_channel_filter(user_id: str, channel_id: str) -> Dict[str, Any]:
        with get_db() as conn:
            row = conn.execute(
                "SELECT keyword, min_minutes, max_minutes, min_views FROM user_yt_channel_filters WHERE user_id = ? AND channel_id = ?",
                (user_id, channel_id),
            ).fetchone()
        values = dict(row) if row else {field: None for field in FILTER_FIELDS}
        return {"channel_id": channel_id, **values}

    @staticmethod
    def set_channel_filter(user_id: str, channel_id: str, values: Dict[str, Any]) -> Dict[str, Any]:
        """Save a channel filter; a filter with no criteria is removed. Keywords are '|'-separated, lengths in minutes."""
        terms = [term.strip() for term in (values.get("keyword") or "").split("|")]
        keyword = "|".join(term for term in terms if term) or None
        stored = {
            "keyword": keyword,
            "min_minutes": values.get("min_minutes"),
            "max_minutes": values.get("max_minutes"),
            "min_views": values.get("min_views"),
        }
        with get_db() as conn:
            if all(stored[field] is None for field in FILTER_FIELDS):
                conn.execute("DELETE FROM user_yt_channel_filters WHERE user_id = ? AND channel_id = ?", (user_id, channel_id))
            else:
                conn.execute(
                    """INSERT INTO user_yt_channel_filters (user_id, channel_id, keyword, min_minutes, max_minutes, min_views, updated_at)
                       VALUES (?, ?, ?, ?, ?, ?, ?)
                       ON CONFLICT (user_id, channel_id) DO UPDATE SET
                           keyword = excluded.keyword, min_minutes = excluded.min_minutes,
                           max_minutes = excluded.max_minutes, min_views = excluded.min_views,
                           updated_at = excluded.updated_at""",
                    (user_id, channel_id, keyword, stored["min_minutes"], stored["max_minutes"], stored["min_views"], now_iso()),
                )
            conn.commit()
        return {"channel_id": channel_id, **stored}

    @staticmethod
    def get_stats(user_id: str) -> Dict[str, Any]:
        with get_db() as conn:
            cursor = conn.cursor()
            cursor.execute("SELECT COUNT(*) FROM yt_channels")
            total_channels = cursor.fetchone()[0]

            cursor.execute("SELECT COUNT(*) FROM yt_videos")
            total_videos = cursor.fetchone()[0]

            cursor.execute("""
                SELECT COUNT(*) FROM yt_videos v
                LEFT JOIN user_progress p ON p.media_id = v.video_id AND p.user_id = ? AND p.media_type = 'youtube'
                WHERE COALESCE(p.watched, 0) = 0
            """, (user_id,))
            unwatched_videos = cursor.fetchone()[0]

            # upload_date is date-only, so "last 24h" means today or yesterday (UTC, as SQLite's date('now')).
            cursor.execute(f"""
                SELECT COUNT(*) FROM yt_videos v
                {YOUTUBE_PROGRESS_JOIN}
                {CHANNEL_FILTER_JOIN}
                WHERE COALESCE(p.watched, 0) = 0
                  AND v.upload_date >= date('now', '-1 day')
                  AND {CHANNEL_FILTER_PASSES}
                  AND (v.channel_id IN (
                          SELECT source_id FROM user_yt_subscriptions WHERE user_id = ? AND kind = 'channel'
                      )
                      OR v.video_id IN (
                          SELECT i.video_id FROM yt_playlist_items i
                          JOIN user_yt_subscriptions s ON s.source_id = i.playlist_id AND s.kind = 'playlist'
                          WHERE s.user_id = ?
                      ))
            """, (user_id, user_id, user_id, user_id))
            unwatched_recent_videos = cursor.fetchone()[0]
            
            cursor.execute("""
                SELECT COUNT(*) FROM yt_videos v
                INNER JOIN user_progress p ON p.media_id = v.video_id AND p.user_id = ? AND p.media_type = 'youtube'
                WHERE p.watched = 1
            """, (user_id,))
            watched_videos = cursor.fetchone()[0]

            cursor.execute("SELECT COUNT(*) FROM movies WHERE file_status = 'available'")
            total_movies = cursor.fetchone()[0]

            cursor.execute("SELECT COUNT(*) FROM shows WHERE file_status = 'available'")
            total_shows = cursor.fetchone()[0]

            cursor.execute("SELECT COUNT(*) FROM episodes WHERE file_status = 'available'")
            total_episodes = cursor.fetchone()[0]
            
            return {
                "total_channels": total_channels,
                "total_videos": total_videos,
                "unwatched_videos": unwatched_videos,
                "unwatched_recent_videos": unwatched_recent_videos,
                "watched_videos": watched_videos,
                "total_movies": total_movies,
                "total_shows": total_shows,
                "total_episodes": total_episodes
            }
