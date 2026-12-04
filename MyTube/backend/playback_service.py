import json
import logging
from typing import Dict, Any, Optional, List
from urllib.parse import urlencode
from backend.config import (
    REMAINING_SECONDS_THRESHOLD,
)
from fastapi import HTTPException
from backend.database import get_db, now_iso, find_media_item
from backend.jellyfin_client import jellyfin
from backend.user_service import UserService
from backend.youtube import live

logger = logging.getLogger("mytube.playback")

# Target bitrate (bits/sec) per video height. Used for Jellyfin presets and for the data-usage estimate of every source.
BITRATE_BY_HEIGHT = {
    2160: 20_000_000,
    1440: 12_000_000,
    1080: 10_000_000,
    720: 4_000_000,
    480: 1_500_000,
    360: 750_000,
    240: 400_000,
    144: 150_000,
}
AUDIO_ONLY_BITRATE = 128_000
DEFAULT_HEIGHT = 1080


def mb_per_hour_for_bitrate(bitrate: int) -> int:
    """Decimal megabytes per hour of media at the given bitrate."""
    return round(bitrate * 3600 / 8 / 1_000_000)


def mb_per_hour_for_height(height: int) -> int:
    """Estimated data per hour for a video height. Rounds up to the next ladder rung so in-between heights are not under-estimated."""
    rungs = sorted(BITRATE_BY_HEIGHT)
    rung = next((h for h in rungs if h >= height), rungs[-1])
    return mb_per_hour_for_bitrate(BITRATE_BY_HEIGHT[rung])


def _requested_height(quality: Optional[str]) -> Optional[int]:
    """Parse an explicit "720p"-style quality; "auto" and unknown values return None."""
    if quality and quality.endswith("p") and quality[:-1].isdigit():
        return int(quality[:-1])
    return None


def _served_height(heights: List[int], wanted: int) -> Optional[int]:
    """Mirrors live._pick_video: highest rendition at or below the wanted height, otherwise the lowest."""
    within = [h for h in heights if h <= wanted]
    if within:
        return max(within)
    return min(heights) if heights else None


def _hls_url(video_id: str, playlist: str, params: Dict[str, Any]) -> str:
    query = urlencode(params)
    base = f"/api/yt/hls/{video_id}/{playlist}"
    return f"{base}?{query}" if query else base

class PlaybackService:
    @staticmethod
    def get_playback_data(
        video_id: str,
        user_id: str,
        audio_stream_index: Optional[str] = None,
        quality: Optional[str] = None,
        mode: Optional[str] = None
    ) -> Optional[Dict[str, Any]]:
        """Retrieve stream URL, quality choices, tracks, and the user's resume state for client playback across YouTube, Movies, and Episodes."""
        with get_db() as conn:
            cursor = conn.cursor()
            media, media_type = find_media_item(cursor, video_id)
            if not media:
                media = PlaybackService._live_youtube_media(video_id)
            if not media:
                return None
            progress = UserService.progress_fields(UserService.get_progress(cursor, user_id, video_id))

        item_id = media["jellyfin_item_id"]
        if item_id is None:
            return PlaybackService._streamed_youtube_playback(media, progress, mode, quality, audio_stream_index)

        # Jellyfin audio indexes are integers; YouTube format IDs are strings and never reach this path
        requested_audio = int(audio_stream_index) if audio_stream_index is not None and audio_stream_index.isdigit() else None

        audio_meta_labels: List[str] = []
        raw_audio_meta = media.get("audio_meta") or ""
        if raw_audio_meta:
            try:
                audio_meta_labels = json.loads(raw_audio_meta)
            except Exception:
                pass
        
        audio_tracks = []
        subtitle_tracks = []
        video_stream = {}
        try:
            jf_item = jellyfin.get_item_details(item_id)
            streams = jf_item.get("MediaStreams", [])
            audio_pos = 0
            for s in streams:
                stype = s.get("Type")
                sindex = s.get("Index")
                lang = s.get("Language", "und")
                title = s.get("DisplayTitle", lang)
                codec = s.get("Codec", "")
                
                if stype == "Video" and not video_stream:
                    video_stream = s
                elif stype == "Audio":
                    if audio_pos < len(audio_meta_labels):
                        custom_label = audio_meta_labels[audio_pos]
                        display_label = f"Track {audio_pos + 1}: {custom_label}"
                    else:
                        display_label = f"Track {audio_pos + 1}: {title}"
                    audio_tracks.append({
                        "index": sindex,
                        "language": lang,
                        "title": display_label,
                        "codec": codec,
                        "is_default": audio_pos == 0
                    })
                    audio_pos += 1
                elif stype == "Subtitle":
                    subtitle_tracks.append({
                        "index": sindex,
                        "language": lang,
                        "title": s.get("Title") or title,
                        "codec": codec,
                        "url": f"/api/videos/{video_id}/subtitles/{sindex}.vtt",
                        "direct_url": jellyfin.get_subtitle_url(item_id, sindex),
                        "is_default": s.get("IsDefault", False)
                    })
        except Exception as e:
            logger.warning(f"Failed to fetch streams from Jellyfin for {item_id}: {e}")

        first_audio_index = audio_tracks[0]["index"] if audio_tracks else 1
        target_audio_index = requested_audio if requested_audio is not None else first_audio_index
        use_hls_for_audio = (requested_audio is not None and requested_audio != first_audio_index)

        # Inspect video properties
        video_width = video_stream.get("Width") or 0
        video_height = video_stream.get("Height") or 0
        video_codec = (video_stream.get("Codec") or "").lower()
        is_over_1080p = (video_width > 1920 or video_height > 1080)
        is_hevc = ("hevc" in video_codec or "h265" in video_codec)

        # Inspect target audio codec compatibility
        target_audio = next((a for a in audio_tracks if a["index"] == target_audio_index), None)
        target_audio_codec = (target_audio.get("codec") or "").lower() if target_audio else ""
        unsupported_audio_codecs = {"truehd", "eac3", "dts", "dtshd", "dca", "mlp"}
        needs_audio_transcode = target_audio_codec in unsupported_audio_codecs

        # Quality presets; the bitrate ladder is shared with the data-usage estimate
        quality_map = {
            "1080p": {"width": 1920, "height": 1080, "bitrate": BITRATE_BY_HEIGHT[1080]},
            "720p": {"width": 1280, "height": 720, "bitrate": BITRATE_BY_HEIGHT[720]},
            "480p": {"width": 854, "height": 480, "bitrate": BITRATE_BY_HEIGHT[480]},
            "360p": {"width": 640, "height": 360, "bitrate": BITRATE_BY_HEIGHT[360]},
            "240p": {"width": 426, "height": 240, "bitrate": BITRATE_BY_HEIGHT[240]},
            "144p": {"width": 256, "height": 144, "bitrate": BITRATE_BY_HEIGHT[144]},
        }

        # Resolve requested quality; no quality requested defaults to 480p, explicit "direct" keeps the original stream
        if quality is None:
            quality = "480p"
        if quality == "direct":
            active_quality = "direct"
            use_hls = False
            q_cfg = quality_map["1080p"]
        elif quality in quality_map:
            active_quality = quality
            use_hls = True
            q_cfg = quality_map[quality]
        elif quality == "audio_only" and audio_tracks:
            active_quality = "audio_only"
            use_hls = False
            q_cfg = quality_map["1080p"]
        else:
            active_quality = "auto"
            q_cfg = quality_map["1080p"]
            # Enforce 1080p HLS + AAC transcode if 4K, HEVC, unsupported audio, or audio track switch
            use_hls = bool(is_over_1080p or is_hevc or needs_audio_transcode or use_hls_for_audio)

        def preset_entry(preset_id):
            mb_per_hour = mb_per_hour_for_bitrate(quality_map[preset_id]["bitrate"])
            return {
                "id": preset_id,
                "label": f"{preset_id} ({mb_per_hour} MB/h)",
                "is_active": active_quality == preset_id,
                "mb_per_hour": mb_per_hour,
            }

        available_qualities = [
            {
                "id": "auto",
                "label": "Auto (1080p)",
                "is_active": active_quality == "auto",
                "mb_per_hour": mb_per_hour_for_height(DEFAULT_HEIGHT),
            },
            *[preset_entry(preset_id) for preset_id in ("1080p", "720p", "480p", "360p", "240p", "144p")],
        ]
        if audio_tracks:
            available_qualities.append({
                "id": "audio_only",
                "label": "Audio only",
                "is_active": active_quality == "audio_only",
                "mb_per_hour": mb_per_hour_for_bitrate(AUDIO_ONLY_BITRATE),
            })
        available_qualities.append({
            "id": "direct",
            "label": "Original / Direct",
            "is_active": active_quality == "direct",
            "mb_per_hour": mb_per_hour_for_height(video_height or DEFAULT_HEIGHT),
        })

        # Clean up any previous active ffmpeg encoding sessions before starting a new stream
        jellyfin.stop_active_encodings("mytube_web")
        jellyfin.stop_active_encodings("mytube_ios")

        stream_url = jellyfin.get_stream_url(item_id, audio_stream_index=target_audio_index)
        audio_only_url = (
            jellyfin.get_audio_only_url(item_id, target_audio_index)
            if active_quality == "audio_only"
            else None
        )
        hls_url = jellyfin.get_hls_url(
            item_id,
            audio_stream_index=target_audio_index,
            max_width=q_cfg["width"],
            max_height=q_cfg["height"],
            video_bitrate=q_cfg["bitrate"],
            audio_codec="aac",
            allow_video_copy=True,
        )
        hls_ios_url = jellyfin.get_hls_ios_url(item_id, audio_stream_index=target_audio_index)

        # Format title and display info based on media type
        if media_type == "movie":
            display_title = media["title"]
            channel_name = str(media.get("release_year") or "Movie")
            channel_id = "movies"
            thumb = media.get("backdrop_url") or media.get("poster_url") or ""
            desc = media.get("overview") or ""
            upload_date = str(media.get("release_year") or "")
        elif media_type == "episode":
            display_title = f"{media['show_name']} - S{media['season_number']}:E{media['episode_number']} {media['title']}"
            channel_name = media["show_name"]
            channel_id = media["show_id"]
            thumb = media.get("thumbnail_url") or ""
            desc = media.get("overview") or ""
            upload_date = media.get("premiere_date") or ""
        else:
            display_title = media["title"]
            channel_name = media["channel_name"]
            channel_id = media.get("channel_id") or ""
            thumb = media.get("thumbnail_url") or ""
            desc = media.get("description") or ""
            upload_date = media.get("upload_date") or ""

        return {
            "video_id": media["video_id"],
            "title": display_title,
            "description": desc,
            "upload_date": upload_date,
            "channel_id": channel_id,
            "channel_name": channel_name,
            "channel_thumbnail_url": media.get("channel_thumbnail_url") or "",
            "duration": media["duration"],
            "playback_position": progress["playback_position"],
            "watched": bool(progress["watched"]),
            "thumbnail_url": thumb,
            "stream_url": stream_url,
            "audio_only_url": audio_only_url,
            "hls_url": hls_url,
            "hls_ios_url": hls_ios_url,
            "use_hls": use_hls,
            "current_quality": active_quality,
            "qualities": available_qualities,
            "selected_audio_index": target_audio_index,
            "jellyfin_item_id": item_id,
            "media_type": media_type,
            "audio_tracks": audio_tracks,
            "subtitles": subtitle_tracks,
        }

    @staticmethod
    def _live_youtube_media(video_id: str) -> Optional[Dict[str, Any]]:
        """Metadata for a YouTube video from search that the extractor has not stored yet."""
        try:
            live.check_ids(video_id)
            info = live.video(video_id)
        except HTTPException:
            return None
        raw_date = info.get("upload_date") or ""
        upload_date = f"{raw_date[:4]}-{raw_date[4:6]}-{raw_date[6:]}" if len(raw_date) == 8 and raw_date.isdigit() else ""
        return {
            "video_id": video_id,
            "title": info.get("title") or video_id,
            "description": info.get("description") or "",
            "upload_date": upload_date,
            "channel_id": info.get("channel_id") or "",
            "channel_name": info.get("channel") or "",
            "channel_thumbnail_url": "",
            "duration": info.get("duration"),
            "view_count": info.get("views"),
            "thumbnail_url": f"https://i.ytimg.com/vi/{video_id}/hqdefault.jpg",
            "jellyfin_item_id": None,
        }

    @staticmethod
    def _streamed_youtube_playback(
        media: Dict[str, Any],
        progress: Dict[str, Any],
        mode: Optional[str],
        quality: Optional[str],
        audio_stream_index: Optional[str],
    ) -> Dict[str, Any]:
        """Playback payload for a YouTube video streamed through /api/yt (no download, no Jellyfin item)."""
        video_id = media["video_id"]
        try:
            info = live.video(video_id)
        except Exception as e:
            logger.warning(f"Failed to read YouTube formats for {video_id}: {e}")
            info = {}

        heights = sorted({q["height"] for q in info.get("qualities") or []}, reverse=True)
        audio_tracks_info = info.get("audio_tracks") or []
        default_audio = info.get("default_audio")

        requested_height = _requested_height(quality)
        auto_height = _served_height(heights, live.DEFAULT_HEIGHT)
        served_height = _served_height(heights, requested_height) if requested_height is not None else auto_height
        active_quality = f"{served_height}p" if requested_height is not None and served_height is not None else "auto"

        qualities = [{
            "id": "auto",
            "label": f"Auto ({auto_height}p)" if auto_height else "Auto",
            "is_active": active_quality == "auto",
            "mb_per_hour": mb_per_hour_for_height(auto_height or DEFAULT_HEIGHT),
        }]
        for h in heights:
            mb_per_hour = mb_per_hour_for_height(h)
            qualities.append({
                "id": f"{h}p",
                "label": f"{h}p ({mb_per_hour} MB/h)",
                "is_active": active_quality == f"{h}p",
                "mb_per_hour": mb_per_hour,
            })

        track_ids = {t["format_id"] for t in audio_tracks_info}
        requested_audio = audio_stream_index if audio_stream_index in track_ids else None
        selected_audio = requested_audio or default_audio

        # Defaults keep the plain auto URL; explicit choices are added as query params the HLS routes accept
        if mode == "audio":
            hls_url = _hls_url(video_id, "audio.m3u8", {"audio": requested_audio} if requested_audio else {})
        else:
            hls_params: Dict[str, Any] = {}
            if active_quality != "auto":
                hls_params["height"] = served_height
            if requested_audio:
                hls_params["audio"] = requested_audio
            hls_url = _hls_url(video_id, "master.m3u8", hls_params)

        audio_tracks = [{
            "index": t["format_id"],
            "language": t.get("language") or "",
            "title": t["label"],
            "codec": t.get("codec") or "",
            "is_default": t["format_id"] == default_audio,
        } for t in audio_tracks_info]

        subtitles = []
        for i, s in enumerate(info.get("subtitles") or []):
            query = urlencode({"lang": s["lang"], "auto": "true" if s["auto"] else "false"})
            subtitles.append({
                "index": i,
                "language": s["lang"],
                "title": f"{s['name']} (auto)" if s["auto"] else s["name"],
                "codec": "vtt",
                "url": f"/api/yt/video/{video_id}/subtitle?{query}",
                "is_default": False,
            })

        return {
            **PlaybackService._youtube_details(media, progress),
            "stream_url": None,
            "audio_only_url": None,
            "hls_url": hls_url,
            "hls_ios_url": hls_url,
            "use_hls": True,
            "current_quality": active_quality,
            "qualities": qualities,
            "selected_audio_index": selected_audio,
            "jellyfin_item_id": None,
            "media_type": "youtube",
            "audio_tracks": audio_tracks,
            "subtitles": subtitles,
        }

    @staticmethod
    def _youtube_details(media: Dict[str, Any], progress: Dict[str, Any]) -> Dict[str, Any]:
        """Watch-page metadata for a YouTube video, read from the database only."""
        return {
            "video_id": media["video_id"],
            "title": media["title"],
            "description": media.get("description") or "",
            "upload_date": media.get("upload_date") or "",
            "channel_id": media.get("channel_id") or "",
            "channel_name": media.get("channel_name") or "",
            "channel_thumbnail_url": media.get("channel_thumbnail_url") or "",
            "duration": media["duration"],
            "view_count": media.get("view_count"),
            "playback_position": progress["playback_position"],
            "watched": bool(progress["watched"]),
            "thumbnail_url": media.get("thumbnail_url") or "",
            "media_type": "youtube",
        }

    @staticmethod
    def get_video_details(video_id: str, user_id: str) -> Optional[Dict[str, Any]]:
        """DB-only metadata for a YouTube video in the library. Returns None for Jellyfin items and unknown IDs."""
        with get_db() as conn:
            cursor = conn.cursor()
            media, _ = find_media_item(cursor, video_id)
            if not media or media["jellyfin_item_id"] is not None:
                return None
            progress = UserService.progress_fields(UserService.get_progress(cursor, user_id, video_id))
        return PlaybackService._youtube_details(media, progress)

    @staticmethod
    def get_subtitle_vtt(video_id: str, subtitle_index: int) -> Optional[str]:
        with get_db() as conn:
            cursor = conn.cursor()
            media, _ = find_media_item(cursor, video_id)
            if not media or media["jellyfin_item_id"] is None:
                return None
            item_id = media["jellyfin_item_id"]
        try:
            return jellyfin.get_clean_subtitle_vtt(item_id, subtitle_index)
        except Exception as e:
            logger.error(f"Failed to fetch subtitle {subtitle_index} for {video_id}: {e}")
            return None

    @staticmethod
    def update_progress(video_id: str, user_id: str, position_seconds: float, duration_seconds: float) -> Dict[str, Any]:
        """Update the user's playback position and auto-mark watched (>95% for movies/shows, <30s or >=98% for youtube)."""
        now = now_iso()
        remaining_seconds = duration_seconds - position_seconds if duration_seconds > 0 else 999.0
        
        with get_db() as conn:
            cursor = conn.cursor()
            media, media_type = find_media_item(cursor, video_id)
            if not media:
                return {"status": "error", "message": "Media item not found"}
                
            item_id = media["jellyfin_item_id"]
            already_watched = bool(UserService.progress_fields(UserService.get_progress(cursor, user_id, video_id))["watched"])

            # Rule: > 95% duration for movies and shows; < 30s remaining or >= 98% for YouTube
            if media_type in ("movie", "episode"):
                should_mark_watched = (duration_seconds > 0 and position_seconds >= duration_seconds * 0.95)
            else:
                should_mark_watched = (
                    (duration_seconds > 30 and remaining_seconds <= REMAINING_SECONDS_THRESHOLD)
                    or (duration_seconds > 0 and position_seconds >= duration_seconds * 0.98)
                )

            watched = should_mark_watched or already_watched
            cursor.execute("""
                INSERT INTO user_progress (user_id, media_id, media_type, watched, watched_at, playback_position, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(user_id, media_id) DO UPDATE SET
                    watched = excluded.watched,
                    watched_at = COALESCE(user_progress.watched_at, excluded.watched_at),
                    playback_position = excluded.playback_position,
                    updated_at = excluded.updated_at
            """, (user_id, video_id, media_type, int(watched), now if watched else None, position_seconds, now))
            conn.commit()

        if should_mark_watched and not already_watched and item_id:
            jellyfin.mark_played(item_id)

        return {
            "status": "ok",
            "video_id": video_id,
            "user_id": user_id,
            "media_type": media_type,
            "position_seconds": position_seconds,
            "watched": watched,
            "remaining_seconds": remaining_seconds
        }

    @staticmethod
    def sync_progress_to_jellyfin(video_id: str, position_seconds: float) -> None:
        with get_db() as conn:
            cursor = conn.cursor()
            media, _ = find_media_item(cursor, video_id)
            if not media:
                logger.warning("Cannot sync Jellyfin progress: media item %s was not found", video_id)
                return
            item_id = media["jellyfin_item_id"]

        if not item_id:
            return
        jellyfin.report_progress(item_id, int(position_seconds * 10000000))

    @staticmethod
    def mark_watched(video_id: str, user_id: str) -> bool:
        now = now_iso()
        with get_db() as conn:
            cursor = conn.cursor()
            media, media_type = find_media_item(cursor, video_id)
            if not media:
                return False
            item_id = media["jellyfin_item_id"]

            cursor.execute("""
                INSERT INTO user_progress (user_id, media_id, media_type, watched, watched_at, playback_position, updated_at)
                VALUES (?, ?, ?, 1, ?, 0, ?)
                ON CONFLICT(user_id, media_id) DO UPDATE SET
                    watched = 1,
                    watched_at = excluded.watched_at,
                    updated_at = excluded.updated_at
            """, (user_id, video_id, media_type, now, now))
            conn.commit()

        if item_id:
            jellyfin.mark_played(item_id)
        return True

    @staticmethod
    def mark_unwatched(video_id: str, user_id: str) -> bool:
        now = now_iso()
        with get_db() as conn:
            cursor = conn.cursor()
            media, media_type = find_media_item(cursor, video_id)
            if not media:
                return False
            item_id = media["jellyfin_item_id"]

            cursor.execute("""
                INSERT INTO user_progress (user_id, media_id, media_type, watched, watched_at, playback_position, updated_at)
                VALUES (?, ?, ?, 0, NULL, 0, ?)
                ON CONFLICT(user_id, media_id) DO UPDATE SET
                    watched = 0,
                    watched_at = NULL,
                    playback_position = 0,
                    updated_at = excluded.updated_at
            """, (user_id, video_id, media_type, now))
            conn.commit()

        if item_id:
            jellyfin.mark_unplayed(item_id)
        return True
