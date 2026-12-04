import logging
import re
from typing import Any, Dict, Literal, Optional
from fastapi import BackgroundTasks, Depends, FastAPI, Header, HTTPException, Query, Request
from fastapi.responses import Response, StreamingResponse
from fastapi.middleware.cors import CORSMiddleware
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, Field

from backend.config import BASE_DIR
from backend.database import get_db, init_db
from backend.scanner import scan_and_sync
from backend.feed_service import FeedService
from backend.playback_service import PlaybackService
from backend.movies_service import MoviesService
from backend.music_service import MusicService
from backend.shows_service import ShowsService
from backend.user_service import UserService
from backend.jellyfin_client import jellyfin
from backend.synthesis_service import SynthesisError, ask_video_question, load_video_ai, synthesize_subtitle, transcribe_audio
from backend.lyrics_service import find_lyrics, generate_lyrics
from backend.youtube.router import build_router
from backend.youtube.subscriptions import ensure_video_stored

logging.basicConfig(level=logging.INFO, format="%(asctime)s [%(levelname)s] %(name)s: %(message)s")
logger = logging.getLogger("mytube.api")

# Initialize SQLite database
init_db()

app = FastAPI(title="MyTube API", version="1.0.0")

# CORS middleware for local LAN / VPN access from PC, iPad, Android, TV
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

# Request Models
class ProgressPayload(BaseModel):
    position: float
    duration: float
    sync_to_jellyfin: bool = False

class UserPayload(BaseModel):
    name: Optional[str] = None

class SynthesisPayload(BaseModel):
    subtitle_index: int
    subtitle_label: str = Field("", max_length=200)

class QuestionPayload(BaseModel):
    subtitle_index: int
    subtitle_label: str = Field("", max_length=200)
    question: str = Field(..., max_length=2000)

class TranscriptionPayload(BaseModel):
    audio: str = Field(..., min_length=1, max_length=4_000_000)

class MusicFavoritePayload(BaseModel):
    favorite: bool

class MusicPlaylistPayload(BaseModel):
    name: str = Field(..., min_length=1, max_length=80)

class MusicPlaylistTrackPayload(BaseModel):
    track_id: str = Field(..., min_length=1)

def get_current_user(x_mytube_user: Optional[str] = Header(None, alias="X-MyTube-User")) -> Dict[str, Any]:
    """Resolve the MyTube user identified by the X-MyTube-User header."""
    if not x_mytube_user:
        raise HTTPException(status_code=400, detail="X-MyTube-User header required")
    user = UserService.get_user(x_mytube_user)
    if not user:
        raise HTTPException(status_code=404, detail="User not found")
    return user

def normalize_user_name(name: Optional[str]) -> str:
    cleaned = (name or "").strip()
    if not cleaned or len(cleaned) > 40:
        raise HTTPException(status_code=400, detail="Name must be 1-40 characters")
    return cleaned

# Routes
@app.get("/api/users")
def list_users():
    return UserService.list_users()

@app.post("/api/users", status_code=201)
def create_user(payload: UserPayload):
    user = UserService.create_user(normalize_user_name(payload.name))
    if not user:
        raise HTTPException(status_code=409, detail="Name already exists")
    return user

@app.delete("/api/users/{user_id}", status_code=204)
def delete_user(user_id: str):
    """Delete a user and their subscriptions and progress. Media and channels are not affected."""
    if not UserService.delete_user(user_id):
        raise HTTPException(status_code=404, detail="User not found")
    return Response(status_code=204)

@app.post("/api/users/ensure")
def ensure_user(payload: UserPayload):
    """Get or create a user by name (case-insensitive). Used by tvOS after Jellyfin login."""
    return UserService.ensure_user(normalize_user_name(payload.name))

@app.get("/api/home")
def get_home_feed(
    limit: int = Query(50, ge=1, le=200),
    offset: int = Query(0, ge=0),
    unplayed_only: bool = Query(True),
    user: Dict[str, Any] = Depends(get_current_user),
):
    """YouTube-like Subscription Feed: newest videos from the user's subscribed channels, hiding watched."""
    return FeedService.get_home_feed(user["user_id"], limit=limit, offset=offset, unplayed_only=unplayed_only)

@app.get("/api/home/continue-watching")
def get_continue_watching(mode: Literal["in_progress", "recent"] = "in_progress", user: Dict[str, Any] = Depends(get_current_user)):
    """The user's 10 most recently played YouTube videos. mode=in_progress lists started but unfinished ones; mode=recent lists every played one."""
    return FeedService.get_continue_watching(user["user_id"], mode=mode)

@app.get("/api/videos/{video_id}/details")
def get_video_details(video_id: str, user: Dict[str, Any] = Depends(get_current_user)):
    """DB-only YouTube metadata so the watch header renders without waiting on yt-dlp."""
    data = PlaybackService.get_video_details(video_id, user["user_id"])
    if data is None:
        raise HTTPException(status_code=404, detail="YouTube video not found in library")
    return data

@app.get("/api/videos/{video_id}/playback")
def get_playback_info(
    video_id: str,
    audio_stream_index: Optional[str] = Query(None, max_length=32),
    quality: Optional[str] = None,
    mode: Optional[Literal["video", "audio"]] = None,
    user: Dict[str, Any] = Depends(get_current_user),
):
    """Return proxy-backed Jellyfin stream URLs (or the YouTube HLS URL for YouTube items), tracks, and the user's resume position."""
    data = PlaybackService.get_playback_data(
        video_id,
        user["user_id"],
        audio_stream_index=audio_stream_index,
        quality=quality,
        mode=mode,
    )
    if not data:
        raise HTTPException(status_code=404, detail="Video not found")
    return data

@app.get("/api/jellyfin/{item_id}/{resource:path}")
def proxy_jellyfin_media(item_id: str, resource: str, request: Request):
    """Proxy browser media requests so Jellyfin credentials stay server-side."""
    allowed_resource = (
        resource in {"audio", "stream.mkv", "master.m3u8", "main.m3u8"}
        or re.fullmatch(r"hls\d+/[A-Za-z0-9_-]+/[A-Za-z0-9_.-]+", resource) is not None
        or re.fullmatch(r"Images/(?:Primary|Backdrop/\d+)", resource) is not None
        or re.fullmatch(r"(?:[0-9a-f]{32}/)?Subtitles/\d+/Stream\.vtt", resource) is not None
    )
    if not allowed_resource:
        raise HTTPException(status_code=404, detail="Jellyfin resource not found")

    with get_db() as conn:
        cursor = conn.cursor()
        cursor.execute("""
            SELECT 1 FROM movies WHERE jellyfin_item_id = ?
            UNION ALL SELECT 1 FROM shows WHERE jellyfin_item_id = ?
            UNION ALL SELECT 1 FROM episodes WHERE jellyfin_item_id = ?
            LIMIT 1
        """, (item_id, item_id, item_id))
        if not cursor.fetchone():
            raise HTTPException(status_code=404, detail="Jellyfin item not found")

    try:
        upstream = jellyfin.proxy_media_request(
            item_id,
            resource,
            dict(request.query_params),
            request.headers.get("range"),
        )
    except Exception as exc:
        logger.error("Jellyfin media proxy request failed for item %s: %s", item_id, exc)
        raise HTTPException(status_code=502, detail="Unable to reach Jellyfin") from exc

    response_headers = {
        key: upstream.headers[key]
        for key in ("Content-Type", "Content-Length", "Content-Range", "Accept-Ranges", "Last-Modified", "ETag")
        if key in upstream.headers
    }

    def stream_content():
        try:
            yield from upstream.iter_content(chunk_size=64 * 1024)
        finally:
            upstream.close()

    return StreamingResponse(
        stream_content(),
        status_code=upstream.status_code,
        headers=response_headers,
    )

@app.get("/api/videos/{video_id}/subtitles/{sub_index}.vtt")
def get_video_subtitle_vtt(video_id: str, sub_index: int):
    """Serve cleaned WebVTT subtitle from same origin to avoid browser CORS <track> blocking."""
    vtt = PlaybackService.get_subtitle_vtt(video_id, sub_index)
    if vtt is None:
        raise HTTPException(status_code=404, detail="Subtitle not found")
    return Response(content=vtt, media_type="text/vtt; charset=utf-8")

@app.get("/api/videos/{video_id}/ai")
def get_video_ai(video_id: str, user: Dict[str, Any] = Depends(get_current_user)):
    """The user's saved synthesis note and Q&A history for this video."""
    return load_video_ai(user["user_id"], video_id)

@app.post("/api/videos/{video_id}/synthesize")
def synthesize_video_subtitle(
    video_id: str,
    payload: SynthesisPayload,
    user: Dict[str, Any] = Depends(get_current_user),
):
    """AI Markdown synthesis of the complete selected subtitle track. Saved as the user's note for this video, replacing the previous one."""
    try:
        return synthesize_subtitle(user["user_id"], video_id, payload.subtitle_index, payload.subtitle_label)
    except SynthesisError as exc:
        raise HTTPException(status_code=exc.status_code, detail=exc.message) from exc

@app.post("/api/videos/{video_id}/ai/questions")
def ask_question_about_video(
    video_id: str,
    payload: QuestionPayload,
    user: Dict[str, Any] = Depends(get_current_user),
):
    """Ask a follow-up question about the selected subtitle track. Returns the saved question and answer."""
    question = payload.question.strip()
    if not question:
        raise HTTPException(status_code=400, detail="Question is required")
    try:
        messages = ask_video_question(user["user_id"], video_id, payload.subtitle_index, payload.subtitle_label, question)
    except SynthesisError as exc:
        raise HTTPException(status_code=exc.status_code, detail=exc.message) from exc
    return {"messages": messages}

@app.post("/api/transcribe")
def transcribe_speech(
    payload: TranscriptionPayload,
    _user: Dict[str, Any] = Depends(get_current_user),
):
    """Speech-to-text for a short base64 WAV recording, using the same Gemini model as the AI features. Nothing is saved."""
    try:
        return {"text": transcribe_audio(payload.audio)}
    except SynthesisError as exc:
        raise HTTPException(status_code=exc.status_code, detail=exc.message) from exc

@app.post("/api/videos/{video_id}/progress")
def report_playback_progress(
    video_id: str,
    payload: ProgressPayload,
    background_tasks: BackgroundTasks,
    user: Dict[str, Any] = Depends(get_current_user),
):
    """Report the user's playback position. Automatically marks watched if remaining time < 30 seconds."""
    result = PlaybackService.update_progress(video_id, user["user_id"], payload.position, payload.duration)
    if payload.sync_to_jellyfin and result["status"] == "ok" and not result["watched"]:
        background_tasks.add_task(
            PlaybackService.sync_progress_to_jellyfin,
            video_id,
            payload.position,
        )
    return result

@app.post("/api/videos/{video_id}/watched")
def mark_video_watched(video_id: str, user: Dict[str, Any] = Depends(get_current_user)):
    success = PlaybackService.mark_watched(video_id, user["user_id"])
    if not success:
        raise HTTPException(status_code=404, detail="Video not found")
    return {"status": "ok", "video_id": video_id, "watched": True}

@app.post("/api/videos/{video_id}/unwatched")
def mark_video_unwatched(video_id: str, user: Dict[str, Any] = Depends(get_current_user)):
    success = PlaybackService.mark_unwatched(video_id, user["user_id"])
    if not success:
        raise HTTPException(status_code=404, detail="Video not found")
    return {"status": "ok", "video_id": video_id, "watched": False}

@app.get("/api/movies/home")
def get_movies_home(
    filter_type: str = Query("all", pattern="^(all|unwatched)$"),
    user: Dict[str, Any] = Depends(get_current_user),
):
    """Netflix/Prime style homepage for Movies (continue watching, recently added, 5 random genres)."""
    return MoviesService.get_movies_home(user["user_id"], filter_type=filter_type)

@app.get("/api/movies/search")
def search_movies(q: str = Query("", max_length=100), user: Dict[str, Any] = Depends(get_current_user)):
    return {"movies": MoviesService.search_movies(user["user_id"], q)}

@app.get("/api/movies/{movie_id}")
def get_movie_detail(movie_id: str, user: Dict[str, Any] = Depends(get_current_user)):
    """Full movie details with recommendations."""
    detail = MoviesService.get_movie_detail(movie_id, user["user_id"])
    if not detail:
        raise HTTPException(status_code=404, detail="Movie not found")
    return detail

@app.get("/api/shows/home")
def get_shows_home(user: Dict[str, Any] = Depends(get_current_user)):
    """Netflix/Prime style homepage for Shows (continue watching, recently added, 5 random genres)."""
    return ShowsService.get_shows_home(user["user_id"])

@app.get("/api/shows/search")
def search_shows(q: str = Query("", max_length=100), user: Dict[str, Any] = Depends(get_current_user)):
    return {"shows": ShowsService.search_shows(q)}

@app.get("/api/shows/{show_id}")
def get_show_detail(show_id: str, user: Dict[str, Any] = Depends(get_current_user)):
    """Full series details with seasons, episodes, and next episode to watch."""
    detail = ShowsService.get_show_detail(show_id, user["user_id"])
    if not detail:
        raise HTTPException(status_code=404, detail="Show not found")
    return detail

@app.get("/api/music/home")
def get_music_home(user: Dict[str, Any] = Depends(get_current_user)):
    """Music home: random picks, favorites, recently played, forgotten favorites, and browse shelves."""
    return MusicService.get_home(user["user_id"])

@app.get("/api/music/tracks")
def list_music_tracks(q: str = Query("", max_length=100), user: Dict[str, Any] = Depends(get_current_user)):
    return {"tracks": MusicService.get_tracks(user["user_id"], q)}

@app.get("/api/music/artists")
def list_music_artists(user: Dict[str, Any] = Depends(get_current_user)):
    return {"artists": MusicService.get_artists(user["user_id"])}

@app.get("/api/music/artists/{artist:path}")
def get_music_artist(artist: str, user: Dict[str, Any] = Depends(get_current_user)):
    tracks = MusicService.get_artist_tracks(user["user_id"], artist)
    if not tracks:
        raise HTTPException(status_code=404, detail="Artist not found")
    return {"artist": artist, "tracks": tracks}

@app.get("/api/music/collections")
def list_music_collections(user: Dict[str, Any] = Depends(get_current_user)):
    return {"collections": MusicService.get_collections(user["user_id"])}

@app.get("/api/music/collections/by-id/{playlist_id}")
def get_music_collection_by_id(playlist_id: str, user: Dict[str, Any] = Depends(get_current_user)):
    collection = MusicService.get_collection_by_id(user["user_id"], playlist_id)
    if collection is None:
        raise HTTPException(status_code=404, detail="Collection not found")
    return collection

@app.get("/api/music/collections/{collection:path}")
def get_music_collection(collection: str, user: Dict[str, Any] = Depends(get_current_user)):
    tracks = MusicService.get_collection_tracks(user["user_id"], collection)
    if not tracks:
        raise HTTPException(status_code=404, detail="Collection not found")
    return {"collection": collection, "tracks": tracks}

@app.get("/api/music/favorites")
def list_music_favorites(user: Dict[str, Any] = Depends(get_current_user)):
    return {"tracks": MusicService.get_favorites(user["user_id"])}

@app.put("/api/music/tracks/{track_id}/favorite")
def set_music_favorite(track_id: str, payload: MusicFavoritePayload, user: Dict[str, Any] = Depends(get_current_user)):
    if not MusicService.track_exists(track_id):
        raise HTTPException(status_code=404, detail="Track not found")
    MusicService.set_favorite(user["user_id"], track_id, payload.favorite)
    return {"track_id": track_id, "favorite": payload.favorite}

@app.post("/api/music/tracks/{track_id}/played")
def record_music_play(track_id: str, user: Dict[str, Any] = Depends(get_current_user)):
    """Count a play once the listener has heard enough of the track (the client decides when)."""
    if not MusicService.track_exists(track_id):
        raise HTTPException(status_code=404, detail="Track not found")
    MusicService.record_play(user["user_id"], track_id)
    return {"status": "ok"}

@app.get("/api/music/tracks/{track_id}/lyrics")
def get_music_lyrics(track_id: str, user: Dict[str, Any] = Depends(get_current_user)):
    """Lyrics saved for this track, else LRCLIB's synced lyrics, plus their Vietnamese translation (and Pinyin for Chinese) of the lyrics and the song title when one exists. Returns null lyrics when neither exists."""
    track = MusicService.get_track(track_id)
    if track is None:
        raise HTTPException(status_code=404, detail="Track not found")
    return find_lyrics(track)

@app.post("/api/music/tracks/{track_id}/lyrics/generate")
def generate_music_lyrics(track_id: str, regenerate: bool = False, user: Dict[str, Any] = Depends(get_current_user)):
    """Create timed lyrics from the track audio with AI, then save them for every user. Takes minutes. regenerate=true replaces saved lyrics only when the new run succeeds."""
    track = MusicService.get_track(track_id)
    if track is None:
        raise HTTPException(status_code=404, detail="Track not found")
    try:
        return generate_lyrics(track, regenerate=regenerate)
    except SynthesisError as exc:
        raise HTTPException(status_code=exc.status_code, detail=exc.message) from exc

@app.get("/api/music/playlists")
def list_music_playlists(user: Dict[str, Any] = Depends(get_current_user)):
    return {"playlists": MusicService.list_playlists(user["user_id"])}

@app.post("/api/music/playlists", status_code=201)
def create_music_playlist(payload: MusicPlaylistPayload, user: Dict[str, Any] = Depends(get_current_user)):
    name = payload.name.strip()
    if not name:
        raise HTTPException(status_code=400, detail="Playlist name is required")
    return MusicService.create_playlist(user["user_id"], name)

@app.get("/api/music/playlists/{playlist_id}")
def get_music_playlist(playlist_id: str, user: Dict[str, Any] = Depends(get_current_user)):
    playlist = MusicService.get_playlist(user["user_id"], playlist_id)
    if not playlist:
        raise HTTPException(status_code=404, detail="Playlist not found")
    return playlist

@app.put("/api/music/playlists/{playlist_id}")
def rename_music_playlist(playlist_id: str, payload: MusicPlaylistPayload, user: Dict[str, Any] = Depends(get_current_user)):
    name = payload.name.strip()
    if not name:
        raise HTTPException(status_code=400, detail="Playlist name is required")
    if not MusicService.rename_playlist(user["user_id"], playlist_id, name):
        raise HTTPException(status_code=404, detail="Playlist not found")
    return {"playlist_id": playlist_id, "name": name}

@app.delete("/api/music/playlists/{playlist_id}", status_code=204)
def delete_music_playlist(playlist_id: str, user: Dict[str, Any] = Depends(get_current_user)):
    if not MusicService.delete_playlist(user["user_id"], playlist_id):
        raise HTTPException(status_code=404, detail="Playlist not found")
    return Response(status_code=204)

@app.post("/api/music/playlists/{playlist_id}/tracks", status_code=201)
def add_music_playlist_track(playlist_id: str, payload: MusicPlaylistTrackPayload, user: Dict[str, Any] = Depends(get_current_user)):
    if not MusicService.owns_playlist(user["user_id"], playlist_id):
        raise HTTPException(status_code=404, detail="Playlist not found")
    ensure_video_stored(payload.track_id)
    if not MusicService.add_playlist_track(user["user_id"], playlist_id, payload.track_id):
        raise HTTPException(status_code=404, detail="Playlist or track not found")
    return {"status": "ok"}

@app.delete("/api/music/playlists/{playlist_id}/items/{item_id}", status_code=204)
def remove_music_playlist_item(playlist_id: str, item_id: int, user: Dict[str, Any] = Depends(get_current_user)):
    if not MusicService.remove_playlist_item(user["user_id"], playlist_id, item_id):
        raise HTTPException(status_code=404, detail="Playlist item not found")
    return Response(status_code=204)

@app.get("/api/stats")
def get_stats(user: Dict[str, Any] = Depends(get_current_user)):
    return FeedService.get_stats(user["user_id"])

@app.api_route("/api/admin/scan", methods=["GET", "POST"])
def trigger_scan():
    """Sync the Movies and Shows libraries from Jellyfin. YouTube content is not synced here."""
    return scan_and_sync()

@app.post("/api/videos/stop-encodings")
def stop_active_encodings():
    """Stop any active Jellyfin ffmpeg transcode sessions."""
    from backend.jellyfin_client import jellyfin
    jellyfin.stop_active_encodings("mytube_ios")
    jellyfin.stop_active_encodings("mytube_web")
    return {"status": "ok"}

app.include_router(build_router(get_current_user))

class RevalidatingStaticFiles(StaticFiles):
    """Clients such as the Android WebView otherwise reuse a heuristically fresh index.html after a deploy."""

    async def get_response(self, path, scope):
        response = await super().get_response(path, scope)
        response.headers["Cache-Control"] = "no-cache"
        return response

# Serve Frontend PWA Static Files if frontend directory exists
frontend_dir = BASE_DIR / "frontend"
frontend_dir.mkdir(parents=True, exist_ok=True)
app.mount("/", RevalidatingStaticFiles(directory=str(frontend_dir), html=True), name="frontend")
