from typing import Any, Callable, Dict, Literal, Optional

from fastapi import APIRouter, Depends, HTTPException, Query, Response
from pydantic import BaseModel, Field

from backend.feed_service import FeedService
from backend.youtube import live, subscriptions
from backend.youtube.hls import M3U8, audio_master_playlist, master_playlist

SearchSort = Literal["relevance", "date_desc", "date_asc", "views_desc", "views_asc", "duration_desc", "duration_asc"]
ChannelSort = Literal["date_desc", "date_asc", "views_desc", "views_asc", "duration_desc", "duration_asc"]


class YtSubscriptionPayload(BaseModel):
    kind: str
    source_id: str = Field(..., min_length=1, max_length=64)
    title: Optional[str] = Field(None, max_length=200)
    thumbnail_url: Optional[str] = Field(None, max_length=500)
    channel_name: Optional[str] = Field(None, max_length=200)


class ChannelFilterPayload(BaseModel):
    keyword: Optional[str] = Field(None, max_length=200)
    min_minutes: Optional[float] = Field(None, ge=0, le=1440)
    max_minutes: Optional[float] = Field(None, ge=0, le=1440)
    min_views: Optional[int] = Field(None, ge=0)


def build_router(current_user: Callable[..., Dict[str, Any]]) -> APIRouter:
    router = APIRouter(prefix="/api/yt", tags=["youtube"])

    @router.get("/health")
    def health():
        return live.health()

    @router.get("/search")
    def search(
        q: str = Query(..., min_length=1),
        sort: SearchSort = "relevance",
        offset: int = Query(0, ge=0),
        limit: int = Query(20, ge=1, le=50),
    ):
        return live.search_videos(q, sort, offset, limit)

    @router.get("/search/channels")
    def search_channels(q: str = Query(..., min_length=1)):
        return live.search_channels(q)

    @router.get("/search/playlists")
    def search_playlists(q: str = Query(..., min_length=1)):
        return live.search_playlists(q)

    @router.get("/channel")
    def channel(
        ref: str = Query(..., min_length=1),
        sort: ChannelSort = "date_desc",
        offset: int = Query(0, ge=0),
        limit: int = Query(30, ge=1, le=100),
    ):
        return live.channel_videos(ref, sort, offset, limit)

    @router.get("/channel/search")
    def channel_search(
        ref: str = Query(..., min_length=1),
        q: str = Query(..., min_length=1),
        sort: SearchSort = "relevance",
        offset: int = Query(0, ge=0),
        limit: int = Query(30, ge=1, le=100),
    ):
        return live.channel_search(ref, q, sort, offset, limit)

    @router.get("/channel/playlists")
    def channel_playlists(ref: str = Query(..., min_length=1)):
        return live.channel_playlists(ref)

    @router.get("/playlist/{playlist_id}")
    def playlist(
        playlist_id: str,
        offset: int = Query(0, ge=0),
        limit: int = Query(50, ge=1, le=100),
    ):
        return live.playlist_videos(playlist_id, offset, limit)

    @router.get("/related/{video_id}")
    def related(video_id: str):
        return live.related(video_id)

    @router.get("/radio/{video_id}")
    def radio(video_id: str):
        return live.radio(video_id)

    @router.get("/video/{video_id}")
    def video(video_id: str):
        live.check_ids(video_id)
        return live.video(video_id)

    @router.post("/video/{video_id}/import")
    def import_video(video_id: str, user: Dict[str, Any] = Depends(current_user)):
        """Store a YouTube video played from a pasted or shared URL so the watch page and playlists can use it."""
        subscriptions.ensure_video_stored(video_id)
        return {"video_id": video_id}

    @router.get("/video/{video_id}/subtitle")
    def subtitle(
        video_id: str,
        lang: str = Query(..., min_length=1),
        auto: bool = False,
        start: float = Query(0, ge=0),
    ):
        live.check_ids(video_id)
        text = live.subtitle_text(video_id, lang, auto)
        return Response(live.shift_vtt(text, start), media_type="text/vtt; charset=utf-8")

    @router.get("/hls/{video_id}/master.m3u8")
    def hls_master(
        video_id: str,
        height: Optional[int] = Query(None, ge=144, le=4320),
        audio: Optional[str] = Query(None, max_length=32),
    ):
        video_fmt, audio_fmt = live.hls_selection(video_id, height, audio)
        return Response(master_playlist(video_fmt, audio_fmt), media_type=M3U8)

    @router.get("/hls/{video_id}/audio.m3u8")
    def hls_audio_master(video_id: str, audio: Optional[str] = Query(None, max_length=32)):
        return Response(audio_master_playlist(live.audio_selection(video_id, audio)), media_type=M3U8)

    @router.get("/hls/{video_id}/tracks/{fmt_id}/index.m3u8")
    def hls_track_playlist(video_id: str, fmt_id: str):
        live.check_ids(video_id, fmt_id)
        return Response(live.hls_streams.playlist(video_id, fmt_id), media_type=M3U8)

    @router.get("/hls/{video_id}/tracks/{fmt_id}/{idx:int}.ts")
    def hls_segment(video_id: str, fmt_id: str, idx: int):
        live.check_ids(video_id, fmt_id)
        return Response(live.hls_streams.segment(video_id, fmt_id, idx), media_type="video/mp2t")

    @router.get("/subscriptions")
    def list_subscriptions(user: Dict[str, Any] = Depends(current_user)):
        return subscriptions.list_subscriptions(user["user_id"])

    @router.post("/subscriptions", status_code=201)
    def subscribe(payload: YtSubscriptionPayload, user: Dict[str, Any] = Depends(current_user)):
        subscriptions.subscribe(
            user["user_id"], payload.kind, payload.source_id,
            payload.title, payload.thumbnail_url, payload.channel_name,
        )
        return {"kind": payload.kind, "source_id": payload.source_id}

    @router.post("/subscriptions/playlist/{source_id}/sync")
    def sync_subscribed_playlist(source_id: str, user: Dict[str, Any] = Depends(current_user)):
        track_count = subscriptions.sync_playlist(user["user_id"], source_id)
        return {"kind": "playlist", "source_id": source_id, "track_count": track_count}

    @router.delete("/subscriptions/{kind}/{source_id}", status_code=204)
    def unsubscribe(kind: str, source_id: str, user: Dict[str, Any] = Depends(current_user)):
        subscriptions.unsubscribe(user["user_id"], kind, source_id)
        return Response(status_code=204)

    @router.get("/channels/{channel_id}/filter")
    def get_channel_filter(channel_id: str, user: Dict[str, Any] = Depends(current_user)):
        return FeedService.get_channel_filter(user["user_id"], channel_id)

    @router.put("/channels/{channel_id}/filter")
    def set_channel_filter(channel_id: str, payload: ChannelFilterPayload, user: Dict[str, Any] = Depends(current_user)):
        if payload.min_minutes is not None and payload.max_minutes is not None and payload.max_minutes < payload.min_minutes:
            raise HTTPException(status_code=400, detail="max_minutes must be >= min_minutes")
        return FeedService.set_channel_filter(user["user_id"], channel_id, payload.model_dump())

    return router
