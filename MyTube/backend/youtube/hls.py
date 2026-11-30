"""On-demand HLS segments from YouTube.

A track is one upstream HLS playlist: a video rendition or an audio rendition. Its playlist is read once and kept in
memory. Each segment is fetched from YouTube when a client asks for it, so nothing is written to disk and nothing is
downloaded ahead of playback.
"""

import math
import time
import urllib.error
import urllib.request
from typing import Callable
from urllib.parse import urljoin

from fastapi import HTTPException

FETCH_TIMEOUT = 30
REFRESH_INTERVAL = 30
MAX_TRACKS = 32
M3U8 = "application/vnd.apple.mpegurl"


def _parse_playlist(text: str, base: str) -> tuple[list[float], list[str]]:
    if "#EXT-X-ENDLIST" not in text:
        raise HTTPException(status_code=422, detail="Live streams are not supported")
    if "#EXT-X-MAP" in text:
        raise HTTPException(status_code=422, detail="fMP4 playlists are not supported")
    durations: list[float] = []
    uris: list[str] = []
    pending = None
    for raw in text.splitlines():
        line = raw.strip()
        if line.startswith("#EXT-X-BYTERANGE"):
            raise HTTPException(status_code=422, detail="Byte-range playlists are not supported")
        if line.startswith("#EXT-X-KEY") and "METHOD=NONE" not in line:
            raise HTTPException(status_code=422, detail="Encrypted playlists are not supported")
        if line.startswith("#EXTINF:"):
            pending = float(line[len("#EXTINF:"):].split(",")[0])
        elif line and not line.startswith("#") and pending is not None:
            durations.append(pending)
            uris.append(urljoin(base, line))
            pending = None
    if not uris:
        raise HTTPException(status_code=502, detail="Empty HLS playlist")
    return durations, uris


def _fetch_playlist(url: str, headers: dict) -> tuple[list[float], list[str]]:
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=FETCH_TIMEOUT) as r:
            text = r.read().decode("utf-8", "replace")
    except OSError as e:
        raise HTTPException(status_code=502, detail=f"Playlist fetch failed: {e}")
    return _parse_playlist(text, url)


def _download(url: str, headers: dict) -> bytes:
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=FETCH_TIMEOUT) as r:
        return r.read()


def _vod_playlist(durations: list[float]) -> str:
    target = max(1, math.ceil(max(durations)))
    lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-PLAYLIST-TYPE:VOD", f"#EXT-X-TARGETDURATION:{target}",
             "#EXT-X-MEDIA-SEQUENCE:0"]
    for i, d in enumerate(durations):
        lines += [f"#EXTINF:{d:.3f},", f"{i}.ts"]
    lines.append("#EXT-X-ENDLIST")
    return "\n".join(lines) + "\n"


def master_playlist(video_fmt: dict, audio_fmt: dict | None) -> str:
    bandwidth = (video_fmt.get("tbr") or 0) + ((audio_fmt.get("abr") or audio_fmt.get("tbr") or 0) if audio_fmt else 0)
    attrs = [f"BANDWIDTH={int(bandwidth * 1000)}"]
    if video_fmt.get("width") and video_fmt.get("height"):
        attrs.append(f"RESOLUTION={video_fmt['width']}x{video_fmt['height']}")
    attrs.append(f'CODECS="{video_fmt.get("vcodec") or "avc1"},mp4a.40.2"')
    lines = ["#EXTM3U"]
    if audio_fmt:
        name = (audio_fmt.get("format_note") or audio_fmt.get("language") or "Audio").replace('"', "'")
        lang = audio_fmt.get("language") or "und"
        lines.append(f'#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="{name}",LANGUAGE="{lang}",DEFAULT=YES,'
                     f'AUTOSELECT=YES,URI="tracks/{audio_fmt["format_id"]}/index.m3u8"')
        attrs.append('AUDIO="audio"')
    lines.append("#EXT-X-STREAM-INF:" + ",".join(attrs))
    lines.append(f"tracks/{video_fmt['format_id']}/index.m3u8")
    return "\n".join(lines) + "\n"


def audio_master_playlist(audio_fmt: dict) -> str:
    # Apple players reject a variant with BANDWIDTH=0, which happens when YouTube reports no bitrate for the track.
    bandwidth = int((audio_fmt.get("abr") or audio_fmt.get("tbr") or 128) * 1000)
    attrs = f'BANDWIDTH={bandwidth},CODECS="mp4a.40.2"'
    return "\n".join(["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-STREAM-INF:" + attrs,
                      f"tracks/{audio_fmt['format_id']}/index.m3u8"]) + "\n"


class _Track:
    def __init__(self, fmt: dict, durations: list[float], uris: list[str]):
        self.headers = dict(fmt.get("http_headers") or {})
        self.durations = durations
        self.uris = uris
        self.refreshed_at = 0.0


class HlsStreams:
    def __init__(self, resolve_format: Callable[[str, str, bool], dict]):
        """resolve_format(video_id, format_id, fresh) returns the yt-dlp format dict (url and http_headers)."""
        self.resolve_format = resolve_format
        self._tracks: dict[tuple[str, str], _Track] = {}

    def track(self, video_id: str, fmt_id: str) -> _Track:
        key = (video_id, fmt_id)
        track = self._tracks.get(key)
        if track is None:
            fmt = self.resolve_format(video_id, fmt_id, False)
            durations, uris = _fetch_playlist(fmt["url"], dict(fmt.get("http_headers") or {}))
            track = _Track(fmt, durations, uris)
            if len(self._tracks) >= MAX_TRACKS:
                self._tracks.pop(next(iter(self._tracks)))
            self._tracks[key] = track
        return track

    def playlist(self, video_id: str, fmt_id: str) -> str:
        return _vod_playlist(self.track(video_id, fmt_id).durations)

    def segment(self, video_id: str, fmt_id: str, idx: int) -> bytes:
        track = self.track(video_id, fmt_id)
        if not 0 <= idx < len(track.uris):
            raise HTTPException(status_code=404, detail="Segment not found")
        try:
            return _download(track.uris[idx], track.headers)
        except urllib.error.HTTPError as e:
            if e.code not in (401, 403, 410):
                raise HTTPException(status_code=502, detail=f"Segment {idx} failed: HTTP {e.code}")
        except OSError as e:
            raise HTTPException(status_code=502, detail=f"Segment {idx} failed: {e}")
        self._refresh(video_id, fmt_id, track)
        try:
            return _download(track.uris[idx], track.headers)
        except OSError as e:
            raise HTTPException(status_code=502, detail=f"Segment {idx} failed after refresh: {e}")

    def _refresh(self, video_id: str, fmt_id: str, track: _Track) -> None:
        """Signed URLs expire. Refreshing at most once per REFRESH_INTERVAL keeps parallel requests from each
        re-extracting the video."""
        if time.time() - track.refreshed_at < REFRESH_INTERVAL:
            return
        track.refreshed_at = time.time()
        fmt = self.resolve_format(video_id, fmt_id, True)
        _, uris = _fetch_playlist(fmt["url"], dict(fmt.get("http_headers") or {}))
        if len(uris) != len(track.uris):
            raise HTTPException(status_code=502, detail="Refreshed playlist changed length")
        track.headers = dict(fmt.get("http_headers") or {})
        track.uris = uris
