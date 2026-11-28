"""Background mirror of YouTube HLS segments on disk.

A track is one upstream HLS playlist: a video rendition or an audio rendition. Once a client registers a track, all of
its segments are downloaded whether or not anyone is watching, so the whole video ends up on disk. A segment request
for something not downloaded yet waits for it. Videos idle longer than the TTL are removed, and the total size is kept
under a cap by removing the least recently used videos first.
"""

import math
import os
import shutil
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Callable
from urllib.parse import urljoin

from fastapi import HTTPException

IDLE_TTL = 60 * 60
MAX_BYTES = 10 * 1024**3
WORKERS = 6
FETCH_TIMEOUT = 30
WAIT_TIMEOUT = 60
REFRESH_INTERVAL = 30
JANITOR_INTERVAL = 30
MAX_BACKOFF = 30
M3U8 = "application/vnd.apple.mpegurl"

# Scheduler bands, most urgent first: a segment a client is waiting for, the rest of a track from the playback
# position, then the part before it. Inside a band the most recently used video goes first.
WAITING, AHEAD, BEHIND = 0, 1, 2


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


class _Track:
    def __init__(self, fmt: dict, owner: "_Video", durations: list[float], uris: list[str]):
        self.fmt_id = fmt["format_id"]
        self.owner = owner
        self.dir = owner.dir / self.fmt_id
        self.headers = dict(fmt.get("http_headers") or {})
        self.durations = durations
        self.uris = uris
        self.done = [False] * len(uris)
        self.inflight: set[int] = set()
        self.waiting: set[int] = set()
        self.retry_at: dict[int, float] = {}
        self.failures: dict[int, int] = {}
        # A failing track pauses as a whole, so one rejected host does not turn into a flood of requests.
        self.backoff = 0
        self.pause_until = 0.0
        self.focus = 0
        self.bytes = 0
        self.refreshed_at = 0.0


class _Video:
    def __init__(self, video_id: str, root: Path):
        self.id = video_id
        self.dir = root / video_id
        self.lock = threading.Lock()
        self.tracks: dict[str, _Track] = {}
        self.last_access = time.time()

    @property
    def bytes(self) -> int:
        return sum(t.bytes for t in self.tracks.values())


def _next_segment(track: _Track, now: float) -> tuple[int, int, int] | None:
    """Returns (band, order, index) of the track's next segment. Order ranks tracks inside a band, so the video and
    audio tracks of one seek are fetched side by side instead of one track starving the other."""
    if track.pause_until > now:
        return None

    def ready(i: int) -> bool:
        return not track.done[i] and i not in track.inflight and track.retry_at.get(i, 0) <= now

    waiting = [i for i in track.waiting if ready(i)]
    if waiting:
        return WAITING, 0, min(waiting)
    n = len(track.done)
    ahead = next((i for i in range(track.focus, n) if ready(i)), None)
    if ahead is not None:
        return AHEAD, ahead - track.focus, ahead
    behind = next((i for i in range(min(track.focus, n)) if ready(i)), None)
    return None if behind is None else (BEHIND, behind, behind)


class HlsCache:
    def __init__(self, root: Path, resolve_format: Callable[[str, str, bool], dict], *, idle_ttl: float = IDLE_TTL,
                 max_bytes: int = MAX_BYTES, workers: int = WORKERS):
        """resolve_format(video_id, format_id, fresh) returns the yt-dlp format dict (url and http_headers)."""
        self.root = root
        self.resolve_format = resolve_format
        self.idle_ttl = idle_ttl
        self.max_bytes = max_bytes
        self._cv = threading.Condition()
        self._videos: dict[str, _Video] = {}
        # The registry lives in memory, so files left by an earlier run would never be evicted.
        shutil.rmtree(root, ignore_errors=True)
        root.mkdir(parents=True, exist_ok=True)
        for _ in range(workers):
            threading.Thread(target=self._worker, daemon=True).start()
        threading.Thread(target=self._janitor, daemon=True).start()

    def _video(self, video_id: str) -> _Video:
        with self._cv:
            video = self._videos.get(video_id)
            if video is None:
                video = self._videos[video_id] = _Video(video_id, self.root)
            video.last_access = time.time()
            return video

    def track(self, video_id: str, fmt_id: str) -> _Track:
        """Registers the track on first use. Its playlist is fetched once, and downloads start right away."""
        video = self._video(video_id)
        track = video.tracks.get(fmt_id)
        if track is not None:
            return track
        with video.lock:
            track = video.tracks.get(fmt_id)
            if track is None:
                fmt = self.resolve_format(video_id, fmt_id, False)
                durations, uris = _fetch_playlist(fmt["url"], dict(fmt.get("http_headers") or {}))
                track = _Track(fmt, video, durations, uris)
                track.dir.mkdir(parents=True, exist_ok=True)
                with self._cv:
                    video.tracks[fmt_id] = track
                    self._cv.notify_all()
            return track

    def playlist(self, video_id: str, fmt_id: str) -> str:
        return _vod_playlist(self.track(video_id, fmt_id).durations)

    def segment(self, video_id: str, fmt_id: str, idx: int) -> Path:
        track = self.track(video_id, fmt_id)
        with self._cv:
            if not 0 <= idx < len(track.done):
                raise HTTPException(status_code=404, detail="Segment not found")
            track.focus = idx
            if not track.done[idx]:
                track.waiting.add(idx)
                self._cv.notify_all()
                deadline = time.monotonic() + WAIT_TIMEOUT
                try:
                    while not track.done[idx]:
                        left = deadline - time.monotonic()
                        if left <= 0 or self._videos.get(video_id) is not track.owner:
                            raise HTTPException(status_code=504, detail="Segment download timed out")
                        self._cv.wait(left)
                finally:
                    track.waiting.discard(idx)
        return track.dir / f"{idx}.ts"

    def coverage(self, video_id: str, video_fmt_id: str, audio_fmt_id: str | None) -> dict:
        """Seconds of the timeline on disk for both tracks. Read-only, so an open player polling this does not keep the
        video alive; tracks not registered yet report nothing."""
        with self._cv:
            video = self._videos.get(video_id)
            video_track = video.tracks.get(video_fmt_id) if video else None
            audio = video.tracks.get(audio_fmt_id) if video and audio_fmt_id else None
            if video_track is None or (audio_fmt_id and audio is None):
                return {"duration": 0, "ranges": []}
            runs: list[list[float]] = []
            t = 0.0
            for i, d in enumerate(video_track.durations):
                if video_track.done[i] and (audio is None or (i < len(audio.done) and audio.done[i])):
                    if runs and runs[-1][1] == t:
                        runs[-1][1] = t + d
                    else:
                        runs.append([t, t + d])
                t += d
        return {"duration": round(t, 3), "ranges": [[round(s, 2), round(e, 2)] for s, e in runs]}

    def disk_bytes(self) -> int:
        """Size of everything under the cache root, read from the filesystem. Does not touch any video's last access,
        so polling it does not keep idle videos alive."""
        total = 0
        for dirpath, _, names in os.walk(self.root):
            for name in names:
                try:
                    total += os.path.getsize(os.path.join(dirpath, name))
                except OSError:
                    pass
        return total

    def _pick(self, now: float) -> tuple[_Track, int] | None:
        best = None
        ranked = sorted(self._videos.values(), key=lambda v: v.last_access, reverse=True)
        for rank, video in enumerate(ranked):
            for track in video.tracks.values():
                found = _next_segment(track, now)
                if found is None:
                    continue
                band, order, idx = found
                key = (band, rank, order)
                if best is None or key < best[0]:
                    best = (key, track, idx)
        return None if best is None else (best[1], best[2])

    def _worker(self) -> None:
        while True:
            with self._cv:
                job = self._pick(time.time())
                while job is None:
                    self._cv.wait(5)
                    job = self._pick(time.time())
                track, idx = job
                track.inflight.add(idx)
            try:
                self._fetch(track, idx)
            except Exception as e:
                print(f"[hls] worker error: {e}", flush=True)

    def _fetch(self, track: _Track, idx: int) -> None:
        tmp = track.dir / f"{idx}.part"
        error: Exception | None = None
        size = 0
        try:
            req = urllib.request.Request(track.uris[idx], headers=track.headers)
            with urllib.request.urlopen(req, timeout=FETCH_TIMEOUT) as r:
                data = r.read()
            tmp.write_bytes(data)
            size = len(data)
        except Exception as e:
            error = e
        if isinstance(error, urllib.error.HTTPError) and error.code in (401, 403, 410):
            self._refresh(track)
        with self._cv:
            track.inflight.discard(idx)
            if error is None and self._videos.get(track.owner.id) is track.owner:
                try:
                    os.replace(tmp, track.dir / f"{idx}.ts")
                    track.done[idx] = True
                    track.bytes += size
                    track.failures.pop(idx, None)
                    track.backoff = 0
                except OSError as e:
                    error = e
            if error is not None:
                now = time.time()
                failures = track.failures[idx] = track.failures.get(idx, 0) + 1
                track.retry_at[idx] = now + min(MAX_BACKOFF, 2 ** failures)
                # Only the first failure of a pause starts one; the other in-flight failures are covered by it.
                if now >= track.pause_until:
                    track.backoff += 1
                    delay = min(MAX_BACKOFF, 2 ** track.backoff)
                    track.pause_until = now + delay
                    print(f"[hls] {track.owner.id} {track.fmt_id} segment {idx}: {error}; pausing track {delay}s "
                          f"(pause {track.backoff})", flush=True)
            self._cv.notify_all()
        tmp.unlink(missing_ok=True)

    def _refresh(self, track: _Track) -> None:
        """Signed URLs expire, so the playlist is fetched again with a fresh extraction."""
        video = track.owner
        with video.lock:
            if time.time() - track.refreshed_at < REFRESH_INTERVAL:
                return
            track.refreshed_at = time.time()
            try:
                fmt = self.resolve_format(video.id, track.fmt_id, True)
                _, uris = _fetch_playlist(fmt["url"], dict(fmt.get("http_headers") or {}))
            except Exception as e:
                print(f"[hls] refresh failed for {video.id} {track.fmt_id}: {e}", flush=True)
                return
            if len(uris) != len(track.uris):
                print(f"[hls] refresh changed segment count for {video.id} {track.fmt_id}", flush=True)
                return
            track.headers = dict(fmt.get("http_headers") or {})
            track.uris = uris

    def _janitor(self) -> None:
        while True:
            time.sleep(JANITOR_INTERVAL)
            self.evict()

    def evict(self) -> None:
        now = time.time()
        doomed: list[_Video] = []
        with self._cv:
            for video in list(self._videos.values()):
                if now - video.last_access > self.idle_ttl:
                    doomed.append(self._videos.pop(video.id))
            # The most recently used video is never removed for the size cap.
            ordered = sorted(self._videos.values(), key=lambda v: v.last_access)
            total = sum(v.bytes for v in ordered)
            for video in ordered[:-1]:
                if total <= self.max_bytes:
                    break
                total -= video.bytes
                doomed.append(self._videos.pop(video.id))
            if doomed:
                self._cv.notify_all()
        for video in doomed:
            shutil.rmtree(video.dir, ignore_errors=True)
