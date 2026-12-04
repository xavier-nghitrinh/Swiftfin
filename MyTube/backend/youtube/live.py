import json
import logging
import os
import re
import shutil
import threading
import time
import urllib.request
from contextlib import nullcontext
from datetime import datetime, timezone
from typing import Any
from urllib.parse import quote_plus, urlparse

import yt_dlp
from fastapi import HTTPException

from backend.config import DATA_DIR
from backend.youtube.hls import HlsStreams

logger = logging.getLogger(__name__)

COOKIE_SOURCE = os.environ.get("MYTUBE_LIVE_COOKIES", "")
COOKIE_JAR = os.environ.get("MYTUBE_LIVE_COOKIE_JAR") or str(DATA_DIR / "yt_cookies.txt")
CACHE_TTL = 20 * 60
CHANNEL_SUFFIX = re.compile(r"/(videos|shorts|streams|featured)/?$")
VTT_TIME = re.compile(r"((?:\d+:)?\d{2}:\d{2}[.,]\d{3})\s+-->\s+((?:\d+:)?\d{2}:\d{2}[.,]\d{3})(.*)")
# innertube "params" for each native search order, the same values yt-dlp sends to the search API.
SEARCH_PARAM = {"relevance": "", "views": "CAMSAhAB"}
# Results-page filter that keeps only channels.
CHANNEL_SEARCH_PARAM = "EgIQAg%3D%3D"
# Results-page filter that keeps only playlists.
PLAYLIST_SEARCH_PARAM = "EgIQAw%3D%3D"
# Each sort names the YouTube order to fetch, plus an optional (field, reverse) applied in Python to the fetched pool.
# Fields are "age" (seconds since upload), "views" and "duration" (seconds). reverse is passed to sorted().
SEARCH_SORTS = {
    "relevance": ("relevance", None),
    "date_desc": ("relevance", ("age", False)),
    "date_asc": ("relevance", ("age", True)),
    "views_desc": ("views", None),
    "views_asc": ("relevance", ("views", False)),
    "duration_desc": ("relevance", ("duration", True)),
    "duration_asc": ("relevance", ("duration", False)),
}
# A channel's Videos tab sorts natively by latest, popular and oldest. The other sorts are applied to the latest pool.
CHANNEL_SORTS = {
    "date_desc": ("latest", None),
    "date_asc": ("oldest", None),
    "views_desc": ("popular", None),
    "views_asc": ("latest", ("views", False)),
    "duration_desc": ("latest", ("duration", True)),
    "duration_asc": ("latest", ("duration", False)),
}
# A channel's own search has no native sort, so every sort is applied to the relevance pool.
CHANNEL_SEARCH_SORTS = {
    "relevance": ("relevance", None),
    "date_desc": ("relevance", ("age", False)),
    "date_asc": ("relevance", ("age", True)),
    "views_desc": ("relevance", ("views", True)),
    "views_asc": ("relevance", ("views", False)),
    "duration_desc": ("relevance", ("duration", True)),
    "duration_asc": ("relevance", ("duration", False)),
}
# Python-side sorts work on the first POOL_CAP fetched videos of a listing.
POOL_CAP = 150
# Continuation requests per listing. Each page holds about 20 videos.
MAX_PAGES = 15
MAX_FEEDS = 40
YT_TIMEOUT = 20
YT_HEADERS = {
    "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36",
    "Accept-Language": "en-US,en;q=0.9",
    # Skips the EU consent interstitial, which would replace the listing page.
    "Cookie": "SOCS=CAI",
}
DEFAULT_API = "/youtubei/v1/browse"
# Item renderers that hold a video. One listing page can mix both shapes.
VIDEO_ITEMS = {"videoRenderer", "lockupViewModel"}
INITIAL_DATA = re.compile(r"ytInitialData\s*=\s*")
INNERTUBE_KEY = re.compile(r'"INNERTUBE_API_KEY":\s*"([^"]+)"')
INNERTUBE_VERSION = re.compile(r'"INNERTUBE_CLIENT_VERSION":\s*"([^"]+)"')
CHANNEL_ID = re.compile(r"UC[\w-]{22}")
VIDEO_ID = re.compile(r"[\w-]{11}")
PLAYLIST_ID = re.compile(r"[\w-]{2,64}")
FORMAT_ID = re.compile(r"[\w-]{1,32}")
# Relative upload text such as "2 years ago", "6h ago" or "Streamed 3 days ago".
AGO = re.compile(
    r"(\d+)\s*(seconds?|secs?|s|minutes?|mins?|m|hours?|hrs?|h|days?|d|weeks?|wks?|w|months?|mo|years?|yrs?|y)\s+ago",
    re.I,
)
UNIT_SECONDS = {"second": 1, "minute": 60, "hour": 3600, "day": 86400, "week": 604800, "month": 2629800, "year": 31557600}
COUNT = re.compile(r"(\d[\d,]*(?:\.\d+)?)\s*(thousand|million|billion|[KMB])?(?![a-z])", re.IGNORECASE)
SCALE = {"k": 1_000, "thousand": 1_000, "m": 1_000_000, "million": 1_000_000, "b": 1_000_000_000, "billion": 1_000_000_000}
# Accessibility or view-count text such as "692 views", "8.6 thousand views", "No views" or "1,234 watching".
VIEWS = re.compile(r"^(?:no|\d[\d.,]*\s*[a-z]*)\s*(?:views?|watching)\b", re.IGNORECASE)
# Short count text such as "692" or "8.6K", which is not a channel name.
SHORT_COUNT = re.compile(r"[\d.,]+\s*[kmb]?", re.IGNORECASE)
DURATION = re.compile(r"\d+(?::\d{1,2}){1,2}")
CHIP_LABELS = {"latest": "Latest", "popular": "Popular", "oldest": "Oldest"}
SEARCH_CHANNEL_LIMIT = 5
SEARCH_PLAYLIST_LIMIT = 20
PLAYLIST_LIST_LIMIT = 50
# Used when an HLS master request has no height. The player's default quality must match this.
DEFAULT_HEIGHT = 1080
SUBTITLE_CACHE_TTL = 60 * 60

_feeds: dict[tuple, tuple[float, "_Feed"]] = {}
_feed_lock = threading.Lock()
_related_cache: dict[str, tuple[float, list[dict]]] = {}
RADIO_LIMIT = 30
_video_cache: dict[str, tuple[float, dict]] = {}
_cache_lock = threading.Lock()
_info_locks: dict[str, threading.Lock] = {}
# yt-dlp rewrites the cookie jar when a YoutubeDL instance closes, so instances touching it must not overlap.
_jar_lock = threading.RLock()
_subtitle_cache: dict[tuple[str, str, bool], tuple[float, str]] = {}
_subtitle_lock = threading.Lock()


def _seed_cookie_jar() -> bool:
    """Create the jar from the export when it is missing or the export is newer. Otherwise keep the jar,
    which yt-dlp keeps refreshed with rotated cookies."""
    has_source = bool(COOKIE_SOURCE) and os.path.isfile(COOKIE_SOURCE)
    if has_source and (not os.path.isfile(COOKIE_JAR) or os.path.getmtime(COOKIE_SOURCE) > os.path.getmtime(COOKIE_JAR)):
        shutil.copyfile(COOKIE_SOURCE, COOKIE_JAR)
        os.chmod(COOKIE_JAR, 0o600)
    return os.path.isfile(COOKIE_JAR)


HAS_COOKIES = _seed_cookie_jar()


class _YdlLogger:
    def __init__(self):
        self.warnings: list[str] = []

    def debug(self, msg):
        pass

    def info(self, msg):
        pass

    def warning(self, msg, *args, **kwargs):
        self.warnings.append(msg)

    def error(self, msg, *args, **kwargs):
        self.warnings.append(msg)


def _ydl_opts(log: _YdlLogger, use_cookies: bool, **extra) -> dict:
    opts = {"quiet": True, "skip_download": True, "logger": log}
    if use_cookies and HAS_COOKIES:
        opts["cookiefile"] = COOKIE_JAR
    opts.update(extra)
    return opts


def _run_ydl(url: str, use_cookies: bool = True, **extra) -> tuple[dict, list[str]]:
    log = _YdlLogger()
    lock = _jar_lock if use_cookies and HAS_COOKIES else nullcontext()
    try:
        with lock, yt_dlp.YoutubeDL(_ydl_opts(log, use_cookies, **extra)) as ydl:
            info = ydl.extract_info(url, download=False) or {}
    except yt_dlp.utils.DownloadError as e:
        raise HTTPException(status_code=502, detail=str(e))
    for msg in log.warnings:
        logger.warning("[yt-dlp] %s", msg)
    return info, log.warnings


def _extract(url: str, use_cookies: bool = True, **extra) -> dict:
    info, _ = _run_ydl(url, use_cookies, **extra)
    return info


def _cached_info(video_id: str) -> dict | None:
    with _cache_lock:
        hit = _video_cache.get(video_id)
        if hit and time.time() - hit[0] < CACHE_TTL:
            return hit[1]
    return None


def _video_info(video_id: str, use_cookies: bool = True, fresh: bool = False) -> dict:
    # Metadata and the playlist request can arrive together, so one extraction per video runs while the others wait.
    # `fresh` skips the cache, because a segment URL that YouTube rejected needs a new extraction.
    if not fresh and (hit := _cached_info(video_id)) is not None:
        return hit
    with _cache_lock:
        lock = _info_locks.setdefault(video_id, threading.Lock())
    with lock:
        if not fresh and (hit := _cached_info(video_id)) is not None:
            return hit
        info = _extract(f"https://www.youtube.com/watch?v={video_id}", use_cookies, noplaylist=True)
        if not info.get("id"):
            raise HTTPException(status_code=404, detail="Video not found")
        with _cache_lock:
            _video_cache[video_id] = (time.time(), info)
        return info


def _http(url: str, body: dict | None = None) -> str:
    headers = dict(YT_HEADERS)
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=YT_TIMEOUT) as resp:
            return resp.read().decode("utf-8", "replace")
    except OSError as e:
        raise HTTPException(status_code=502, detail=f"YouTube request failed: {e}")


def _initial_data(html: str) -> dict:
    decoder = json.JSONDecoder()
    for match in INITIAL_DATA.finditer(html):
        try:
            data, _ = decoder.raw_decode(html, match.end())
        except ValueError:
            continue
        if isinstance(data, dict):
            return data
    return {}


def _fetch_page(url: str) -> tuple[dict, dict]:
    """Return the page's ytInitialData and the innertube key and client version that its continuations need."""
    html = _http(url)
    key = INNERTUBE_KEY.search(html)
    version = INNERTUBE_VERSION.search(html)
    ctx = {"key": key[1] if key else None, "version": version[1] if version else None}
    return _initial_data(html), ctx


def _innertube(api: str, ctx: dict, extra: dict) -> dict:
    """POST to an innertube endpoint. extra holds either a continuation token or search query and params."""
    if not ctx["key"] or not ctx["version"]:
        raise HTTPException(status_code=502, detail="YouTube page did not expose its API key")
    url = f"https://www.youtube.com{api}?key={ctx['key']}&prettyPrint=false"
    body = {"context": {"client": {"clientName": "WEB", "clientVersion": ctx["version"]}}, **extra}
    try:
        data = json.loads(_http(url, body))
    except ValueError:
        raise HTTPException(status_code=502, detail="YouTube returned an unreadable response")
    return data if isinstance(data, dict) else {}


def _find(node, wanted: set[str], out: list | None = None) -> list[tuple[str, Any]]:
    """Return (key, value) for every key in wanted, in document order. Matched values are not searched further."""
    out = [] if out is None else out
    if isinstance(node, dict):
        for key, value in node.items():
            if key in wanted:
                out.append((key, value))
            else:
                _find(value, wanted, out)
    elif isinstance(node, list):
        for value in node:
            _find(value, wanted, out)
    return out


def _text(node) -> str | None:
    if isinstance(node, str):
        return node
    if not isinstance(node, dict):
        return None
    if "simpleText" in node:
        return node["simpleText"]
    if "content" in node:
        return node["content"]
    runs = node.get("runs")
    if isinstance(runs, list):
        return "".join(r.get("text", "") for r in runs if isinstance(r, dict)) or None
    return None


def _ago(text: str | None) -> tuple[str, int] | None:
    """Normalise relative upload text to (label, seconds), e.g. "6h ago" -> ("6 hours ago", 21600)."""
    match = AGO.search(text or "")
    if not match:
        return None
    count, raw = int(match[1]), match[2].lower()
    if raw.startswith("mo"):
        unit = "month"
    elif raw.startswith("m"):
        unit = "minute"
    else:
        unit = {"s": "second", "h": "hour", "d": "day", "w": "week", "y": "year"}[raw[0]]
    return f"{count} {unit}{'' if count == 1 else 's'} ago", count * UNIT_SECONDS[unit]


def _views(text: str | None) -> int | None:
    if not text:
        return None
    if text.lower().startswith("no "):
        return 0
    match = COUNT.search(text)
    if not match:
        return None
    return int(float(match[1].replace(",", "")) * SCALE.get((match[2] or "").lower(), 1))


def _seconds(text: str | None) -> int | None:
    if not text or not DURATION.fullmatch(text.strip()):
        return None
    total = 0
    for part in text.strip().split(":"):
        total = total * 60 + int(part)
    return total


def _channel_id(node) -> str | None:
    for _, endpoint in _find(node, {"browseEndpoint"}):
        browse_id = endpoint.get("browseId") if isinstance(endpoint, dict) else None
        if browse_id and CHANNEL_ID.fullmatch(browse_id):
            return browse_id
    return None


def _lockup_rows(meta: dict) -> list[tuple[str | None, str | None]]:
    rows = []
    content = (meta.get("metadata") or {}).get("contentMetadataViewModel") or {}
    for row in content.get("metadataRows") or []:
        for part in row.get("metadataParts") or []:
            text = part.get("text") or {}
            label = part.get("accessibilityLabel") or text.get("accessibilityLabel")
            rows.append((text.get("content"), label))
    return rows


def _video_card(kind: str, value: dict) -> dict | None:
    """Build a tile from a videoRenderer or lockupViewModel. Both shapes appear in listings."""
    if kind == "videoRenderer":
        vid = value.get("videoId")
        title = _text(value.get("title"))
        channel = _text(value.get("ownerText"))
        views = _views(_text(value.get("viewCountText")))
        age = _ago(_text(value.get("publishedTimeText")))
        duration = _seconds(_text(value.get("lengthText")))
    else:
        if value.get("contentType") not in (None, "LOCKUP_CONTENT_TYPE_VIDEO"):
            return None
        vid = value.get("contentId")
        meta = (value.get("metadata") or {}).get("lockupMetadataViewModel") or {}
        title = _text(meta.get("title"))
        channel = views = age = None
        # Rows hold the channel name, the view count and the age in varying order, so each part is classified by its text.
        # The accessibility label is checked first because the visible view count is often a bare number such as "692".
        for content, label in _lockup_rows(meta):
            ago = _ago(label) or _ago(content)
            shown = next((t for t in (label, content) if t and VIEWS.match(t)), None)
            if ago:
                age = age or ago
            elif views is None and shown:
                views = _views(shown)
            elif views is None and content and SHORT_COUNT.fullmatch(content):
                views = _views(content)
            elif channel is None and content:
                channel = content
        badges = [_seconds(b.get("text")) for _, b in _find(value, {"thumbnailBadgeViewModel"})]
        duration = next((d for d in badges if d is not None), None)
    if not isinstance(vid, str) or not VIDEO_ID.fullmatch(vid):
        return None
    age_text, age_seconds = age if age else (None, None)
    return {
        "id": vid,
        "title": title,
        "duration": duration,
        "channel": channel,
        "channel_id": _channel_id(value),
        "views": views,
        "age_text": age_text,
        "age": age_seconds,
        "thumbnail": f"https://i.ytimg.com/vi/{vid}/mqdefault.jpg",
    }


def _listing(data) -> tuple[list[dict], str | None, str | None]:
    """Return the videos on a page or continuation response, plus the next token and its innertube API path."""
    cards: list[dict] = []
    token = api = None
    for kind, value in _find(data, VIDEO_ITEMS | {"continuationItemRenderer"}):
        if kind == "continuationItemRenderer":
            # The feed's own continuation comes first in document order; later ones belong to side panels (e.g. channel about).
            if token is not None:
                continue
            endpoint = value.get("continuationEndpoint") or {}
            next_token = (endpoint.get("continuationCommand") or {}).get("token")
            if next_token:
                token = next_token
                web = (endpoint.get("commandMetadata") or {}).get("webCommandMetadata") or {}
                api = web.get("apiUrl") or api
            continue
        card = _video_card(kind, value)
        if card:
            cards.append(card)
    return cards, token, api


def _channel_cards(data) -> list[dict]:
    channels = []
    for _, value in _find(data, {"channelRenderer"}):
        cid = value.get("channelId")
        if not isinstance(cid, str) or not CHANNEL_ID.fullmatch(cid):
            continue
        thumbs = (value.get("thumbnail") or {}).get("thumbnails") or []
        thumb = thumbs[-1].get("url") if thumbs else None
        channels.append({
            "id": cid,
            "name": _text(value.get("title")),
            "thumbnail": f"https:{thumb}" if thumb and thumb.startswith("//") else thumb,
        })
    return channels


def _ranked(cards: list[dict], rank: tuple[str, bool]) -> list[dict]:
    field, reverse = rank
    known = [c for c in cards if c.get(field) is not None]
    unknown = [c for c in cards if c.get(field) is None]
    return sorted(known, key=lambda c: c[field], reverse=reverse) + unknown


class _Feed:
    """A YouTube listing read one continuation at a time. With a rank, the first POOL_CAP videos are sorted in Python."""

    def __init__(self, ctx: dict, data: dict, api: str, rank, defaults: dict | None = None, meta: dict | None = None):
        self.ctx = ctx
        self.api = api
        self.rank = rank
        self.defaults = defaults or {}
        self.meta = meta or {}
        self.items: list[dict] = []
        self.seen: set[str] = set()
        self.token: str | None = None
        self.pages = 0
        self.closed = False
        self.ranked = False
        self.lock = threading.Lock()
        self._take(data)

    def _take(self, data: dict) -> None:
        cards, token, api = _listing(data)
        self.pages += 1
        for card in cards:
            if card["id"] in self.seen:
                continue
            self.seen.add(card["id"])
            card["channel"] = card["channel"] or self.defaults.get("channel")
            card["channel_id"] = card["channel_id"] or self.defaults.get("channel_id")
            self.items.append(card)
        self.token = token
        self.api = api or self.api
        if token is None or self.pages >= MAX_PAGES:
            self.closed = True

    def _advance(self) -> None:
        if self.token is None:
            self.closed = True
            return
        self._take(_innertube(self.api, self.ctx, {"continuation": self.token}))

    def page(self, offset: int, limit: int) -> tuple[list[dict], bool]:
        with self.lock:
            target = POOL_CAP if self.rank else offset + limit
            while not self.closed and len(self.items) < target:
                self._advance()
            if self.rank and not self.ranked:
                self.items = _ranked(self.items, self.rank)[:POOL_CAP]
                self.ranked = True
                self.closed = True
            chunk = self.items[offset:offset + limit]
            return chunk, offset + len(chunk) < len(self.items) or not self.closed


def _feed_for(key: tuple, build) -> _Feed:
    now = time.time()
    with _feed_lock:
        for stale in [k for k, (ts, _) in _feeds.items() if now - ts >= CACHE_TTL]:
            del _feeds[stale]
        hit = _feeds.get(key)
        if hit:
            _feeds[key] = (now, hit[1])
            return hit[1]
    feed = build()
    with _feed_lock:
        _feeds[key] = (now, feed)
        while len(_feeds) > MAX_FEEDS:
            del _feeds[min(_feeds, key=lambda k: _feeds[k][0])]
    return feed


def _search_feed(q: str, sort: str) -> _Feed:
    native, rank = SEARCH_SORTS[sort]

    def build() -> _Feed:
        # The results page ignores sort parameters in its URL, so the sorted first page is requested from the search API.
        _, ctx = _fetch_page(f"https://www.youtube.com/results?search_query={quote_plus(q)}")
        extra = {"query": q, "params": SEARCH_PARAM[native]} if SEARCH_PARAM[native] else {"query": q}
        data = _innertube("/youtubei/v1/search", ctx, extra)
        return _Feed(ctx, data, "/youtubei/v1/search", rank)

    return _feed_for(("search", q, native, rank), build)


def _channel_meta(data: dict, base: str) -> dict:
    found = _find(data, {"channelMetadataRenderer"})
    meta = found[0][1] if found else {}
    return {"id": meta.get("externalId"), "name": meta.get("title"), "url": meta.get("channelUrl") or base}


def _chip_token(data: dict, label: str) -> str | None:
    for _, chip in _find(data, {"chipViewModel"}):
        if chip.get("text") == label:
            endpoint = (chip.get("tapCommand") or {}).get("innertubeCommand") or {}
            return (endpoint.get("continuationCommand") or {}).get("token")
    return None


def _channel_feed(ref: str, sort: str) -> _Feed:
    native, rank = CHANNEL_SORTS[sort]
    base = _channel_base(ref)

    def build() -> _Feed:
        data, ctx = _fetch_page(f"{base}/videos")
        meta = _channel_meta(data, base)
        if native != "latest":
            token = _chip_token(data, CHIP_LABELS[native])
            if not token:
                raise HTTPException(status_code=404, detail="This sort is not available for the channel")
            data = _innertube(DEFAULT_API, ctx, {"continuation": token})
        defaults = {"channel": meta["name"], "channel_id": meta["id"]}
        return _Feed(ctx, data, DEFAULT_API, rank, defaults, meta)

    return _feed_for(("channel", base, native, rank), build)


def _channel_search_feed(ref: str, q: str, sort: str) -> _Feed:
    _, rank = CHANNEL_SEARCH_SORTS[sort]
    base = _channel_base(ref)

    def build() -> _Feed:
        data, ctx = _fetch_page(f"{base}/search?query={quote_plus(q)}")
        meta = _channel_meta(data, base)
        return _Feed(ctx, data, DEFAULT_API, rank, {"channel": meta["name"], "channel_id": meta["id"]}, meta)

    return _feed_for(("channel-search", base, q, rank), build)


def _exact_age(upload_date: str | None) -> str | None:
    """Age of a video from yt-dlp's YYYYMMDD upload date, e.g. "2.4 years ago"."""
    if not upload_date or not re.fullmatch(r"\d{8}", upload_date):
        return None
    uploaded = datetime.strptime(upload_date, "%Y%m%d").replace(tzinfo=timezone.utc)
    days = (datetime.now(timezone.utc) - uploaded).total_seconds() / 86400
    if days < 1:
        return "Today"
    if days >= 365.25:
        return f"{days / 365.25:.1f} years ago"
    if days >= 30.44:
        return f"{days / 30.44:.1f} months ago"
    return f"{int(days)} days ago"


def _channel_base(ref: str) -> str:
    ref = ref.strip()
    if re.fullmatch(r"UC[\w-]{22}", ref):
        return f"https://www.youtube.com/channel/{ref}"
    if ref.startswith("http"):
        # Only YouTube pages are fetched, so the server never requests an arbitrary host.
        parsed = urlparse(ref)
        if parsed.hostname not in ("youtube.com", "www.youtube.com", "m.youtube.com"):
            raise HTTPException(status_code=400, detail="Not a YouTube channel link")
        return "https://www.youtube.com" + CHANNEL_SUFFIX.sub("", parsed.path.rstrip("/"))
    if not re.fullmatch(r"@?[\w.-]+", ref):
        raise HTTPException(status_code=400, detail="Invalid channel reference")
    return f"https://www.youtube.com/{ref if ref.startswith('@') else '@' + ref}"


def _is_hls(f: dict) -> bool:
    return str(f.get("protocol") or "").startswith("m3u8")


def _is_video_only(f: dict) -> bool:
    return bool(f.get("height")) and f.get("vcodec") not in (None, "none") and f.get("acodec") == "none" \
        and str(f.get("vcodec")).startswith(("avc1", "h264"))


def _is_muxed(f: dict) -> bool:
    return bool(f.get("height")) and f.get("vcodec") not in (None, "none") and f.get("acodec") not in (None, "none")


def _is_audio_only(f: dict) -> bool:
    # HLS audio renditions report vcodec "none" with no acodec, so they are matched on the protocol.
    return _is_hls(f) and f.get("vcodec") == "none"


def _video_candidates(formats: list[dict]) -> list[dict]:
    # Only HLS renditions are cached. A muxed rendition carries its own audio, so it is the fallback for videos with
    # no H.264 video-only rendition.
    hls = [f for f in formats if _is_hls(f)]
    return [f for f in hls if _is_video_only(f)] or [f for f in hls if _is_muxed(f)]


def _pick_video(formats: list[dict], height: int) -> dict | None:
    cands = _video_candidates(formats)
    within = [f for f in cands if f["height"] <= height]
    if within:
        return max(within, key=lambda f: (f["height"], f.get("tbr") or 0))
    return min(cands, key=lambda f: f["height"], default=None)


def _audio_tracks(formats: list[dict]) -> list[dict]:
    best: dict[tuple, dict] = {}
    for f in formats:
        if not _is_audio_only(f):
            continue
        key = (f.get("language") or "", f.get("format_note") or "")
        if key not in best or (f.get("abr") or 0) > (best[key].get("abr") or 0):
            best[key] = f
    tracks = [{
        "format_id": f["format_id"],
        "language": f.get("language"),
        "label": f.get("format_note") or f.get("language") or "Default",
        "abr": f.get("abr"),
        "codec": f.get("acodec"),
        "default": "default" in (f.get("format_note") or "").lower(),
    } for f in best.values()]
    return sorted(tracks, key=lambda t: (not t["default"], t["language"] or "", t["label"]))


def _default_audio_id(tracks: list[dict]) -> str | None:
    # Original + medium, then medium, then the first track. The HLS labels have no "medium", so the first track
    # is preceded by "original", which keeps the dub from being picked on multi-language videos.
    def has(t: dict, word: str) -> bool:
        return word in (t["label"] or "").lower()
    pick = (next((t for t in tracks if has(t, "original") and has(t, "medium")), None)
            or next((t for t in tracks if has(t, "medium")), None)
            or next((t for t in tracks if has(t, "original")), None)
            or (tracks[0] if tracks else None))
    return pick["format_id"] if pick else None


def _direct_vtt(fmts: list[dict]) -> str | None:
    return next(
        (f["url"] for f in fmts if f.get("ext") == "vtt" and not str(f.get("protocol", "")).startswith("m3u8")),
        None,
    )


def _subtitles(info: dict) -> list[dict]:
    result = []
    for auto, field in ((False, "subtitles"), (True, "automatic_captions")):
        for lang, fmts in (info.get(field) or {}).items():
            if not _direct_vtt(fmts):
                continue
            name = next((f.get("name") for f in fmts if f.get("name")), lang)
            result.append({"lang": lang, "name": name, "auto": auto})
    return result


def _vtt_url(info: dict, lang: str, auto: bool) -> str | None:
    pool = info.get("automatic_captions" if auto else "subtitles") or {}
    return _direct_vtt(pool.get(lang, []))


def _parse_ts(value: str) -> float:
    parts = value.replace(",", ".").split(":")
    h, m, s = ("0", *parts) if len(parts) == 2 else parts
    return int(h) * 3600 + int(m) * 60 + float(s)


def _fmt_ts(seconds: float) -> str:
    h, rem = divmod(seconds, 3600)
    m, s = divmod(rem, 60)
    return f"{int(h):02d}:{int(m):02d}:{s:06.3f}"


def shift_vtt(text: str, offset: float) -> str:
    if offset <= 0:
        return text
    out = []
    for block in re.split(r"\n\s*\n", text.replace("\r\n", "\n")):
        lines = block.split("\n")
        idx = next((i for i, line in enumerate(lines) if "-->" in line), None)
        match = VTT_TIME.match(lines[idx].strip()) if idx is not None else None
        if not match:
            out.append(block)
            continue
        start, end = _parse_ts(match[1]) - offset, _parse_ts(match[2]) - offset
        if end <= 0:
            continue
        lines[idx] = f"{_fmt_ts(max(start, 0))} --> {_fmt_ts(end)}{match[3]}"
        out.append("\n".join(lines))
    return "\n\n".join(out) + "\n"


def health() -> dict:
    return {"ok": True, "cookies": HAS_COOKIES, "yt_dlp": yt_dlp.version.__version__}


def search_videos(q: str, sort: str, offset: int, limit: int) -> dict:
    videos, has_more = _search_feed(q, sort).page(offset, limit)
    return {"videos": videos, "has_more": has_more}


def search_channels(q: str) -> dict:
    # yt-dlp's search extractor cannot parse channel lockups, so the channel-filtered search is read from innertube directly.
    try:
        _, ctx = _fetch_page(f"https://www.youtube.com/results?search_query={quote_plus(q)}")
        data = _innertube("/youtubei/v1/search", ctx, {"query": q, "params": CHANNEL_SEARCH_PARAM})
    except HTTPException as e:
        logger.warning("[search] channel results failed: %s", e.detail)
        return {"channels": []}
    return {"channels": _channel_cards(data)[:SEARCH_CHANNEL_LIMIT]}


def search_playlists(q: str) -> dict:
    url = f"https://www.youtube.com/results?search_query={quote_plus(q)}&sp={PLAYLIST_SEARCH_PARAM}"
    try:
        info = _extract(url, use_cookies=False, extract_flat=True, playlistend=SEARCH_PLAYLIST_LIMIT)
    except HTTPException as e:
        logger.warning("[search] playlist results failed: %s", e.detail)
        return {"playlists": []}
    counts = {}
    if any((e or {}).get("playlist_count") is None for e in info.get("entries") or []):
        try:
            page, _ = _fetch_page(url)
            for kind, value in _find(page, {"playlistRenderer", "lockupViewModel"}):
                if kind == "playlistRenderer":
                    pid = value.get("playlistId")
                    text = _text(value.get("videoCountText")) or value.get("videoCount")
                elif value.get("contentType") == "LOCKUP_CONTENT_TYPE_PLAYLIST":
                    pid = value.get("contentId")
                    badges = _find(value.get("contentImage") or {}, {"thumbnailBadgeViewModel"})
                    text = next((badge.get("text") for _, badge in badges if badge.get("text")), None)
                else:
                    continue
                count = _views(str(text)) if text is not None else None
                if pid and count is not None:
                    counts[pid] = count
        except HTTPException as e:
            logger.warning("[search] playlist counts failed: %s", e.detail)
    playlists = []
    for e in info.get("entries") or []:
        pid = (e or {}).get("id") or ""
        if not PLAYLIST_ID.fullmatch(pid) or pid.startswith(("UC", "RD")):
            continue
        thumbs = e.get("thumbnails") or []
        playlists.append({
            "id": pid,
            "title": e.get("title"),
            "channel": e.get("channel") or e.get("uploader"),
            "channel_id": e.get("channel_id") or e.get("uploader_id"),
            "video_count": e.get("playlist_count") if e.get("playlist_count") is not None else counts.get(pid),
            "thumbnail": thumbs[-1].get("url") if thumbs else None,
        })
    return {"playlists": playlists}


def channel_videos(ref: str, sort: str, offset: int, limit: int) -> dict:
    feed = _channel_feed(ref, sort)
    videos, has_more = feed.page(offset, limit)
    return {"channel": feed.meta, "videos": videos, "has_more": has_more}


def channel_search(ref: str, q: str, sort: str, offset: int, limit: int) -> dict:
    videos, has_more = _channel_search_feed(ref, q, sort).page(offset, limit)
    return {"videos": videos, "has_more": has_more}


def _flat_card(e: dict) -> dict | None:
    """Tile from a yt-dlp flat entry (playlist items and channel tabs)."""
    vid = (e or {}).get("id")
    if not isinstance(vid, str) or not VIDEO_ID.fullmatch(vid):
        return None
    return {
        "id": vid,
        "title": e.get("title"),
        "duration": e.get("duration"),
        "channel": e.get("channel") or e.get("uploader"),
        "channel_id": e.get("channel_id"),
        "views": e.get("view_count"),
        "thumbnail": f"https://i.ytimg.com/vi/{vid}/mqdefault.jpg",
    }


def playlist_url(playlist_id: str) -> str:
    return f"https://www.youtube.com/playlist?list={playlist_id}"


def playlist_videos(playlist_id: str, offset: int, limit: int) -> dict:
    check_playlist_id(playlist_id)
    info = _extract(playlist_url(playlist_id), extract_flat=True, playliststart=offset + 1, playlistend=offset + limit + 1)
    cards = [c for c in (_flat_card(e) for e in info.get("entries") or []) if c]
    return {
        "playlist": {
            "id": info.get("id") or playlist_id,
            "title": info.get("title"),
            "channel": info.get("channel") or info.get("uploader"),
            "channel_id": info.get("channel_id") or info.get("uploader_id"),
            "video_count": info.get("playlist_count"),
        },
        "videos": cards[:limit],
        "has_more": len(cards) > limit,
    }


def channel_playlists(ref: str) -> dict:
    base = _channel_base(ref)
    info = _extract(f"{base}/playlists", extract_flat=True, playlistend=PLAYLIST_LIST_LIMIT)
    channel = info.get("channel") or info.get("uploader") or info.get("title")
    channel_id = info.get("channel_id") or info.get("uploader_id")
    playlists = []
    for e in info.get("entries") or []:
        pid = (e or {}).get("id") or ""
        if not PLAYLIST_ID.fullmatch(pid) or pid.startswith("UC"):
            continue
        thumbs = e.get("thumbnails") or []
        playlists.append({
            "id": pid,
            "title": e.get("title"),
            "channel": e.get("channel") or e.get("uploader") or channel,
            "channel_id": e.get("channel_id") or channel_id,
            "video_count": e.get("playlist_count"),
            "thumbnail": thumbs[-1].get("url") if thumbs else None,
        })
    return {"channel": {"name": channel, "id": channel_id}, "playlists": playlists}


def _newest_first(cards: list[dict]) -> list[dict]:
    """Sort by upload age, newest first. Cards without a known age keep their order at the end."""
    return sorted(cards, key=lambda c: (c.get("age") is None, c.get("age") or 0))


def related(video_id: str) -> dict:
    if not VIDEO_ID.fullmatch(video_id):
        raise HTTPException(status_code=404, detail="Video not found")
    now = time.time()
    with _cache_lock:
        hit = _related_cache.get(video_id)
        if hit and now - hit[0] < CACHE_TTL:
            return {"videos": hit[1]}
    data, _ = _fetch_page(f"https://www.youtube.com/watch?v={video_id}&hl=vi&gl=VN")
    secondary = _find(data, {"secondaryResults"})
    cards = _listing(secondary[0][1])[0] if secondary else []
    videos, seen = [], set()
    for card in cards:
        if card["id"] == video_id or card["id"] in seen:
            continue
        seen.add(card["id"])
        videos.append(card)
    videos = _newest_first(videos)
    with _cache_lock:
        _related_cache[video_id] = (now, videos)
    return {"videos": videos}


def radio(video_id: str) -> dict:
    """Songs similar to this one, from YouTube Music's radio mix. Flat extraction keeps it to a few seconds."""
    if not VIDEO_ID.fullmatch(video_id):
        raise HTTPException(status_code=404, detail="Video not found")
    url = f"https://music.youtube.com/watch?v={video_id}&list=RDAMVM{video_id}"
    info = _extract(
        url,
        use_cookies=False,
        extract_flat=True,
        playlistend=RADIO_LIMIT,
        extractor_args={"youtube": {"lang": ["vi"]}},
    )
    videos, seen = [], {video_id}
    for entry in info.get("entries") or []:
        card = _flat_card(entry)
        if card and card["id"] not in seen:
            seen.add(card["id"])
            videos.append(card)
    return {"videos": videos}


def video(video_id: str) -> dict:
    info = _video_info(video_id)
    formats = info.get("formats") or []
    candidates = _video_candidates(formats)
    audio_tracks = _audio_tracks(formats)
    heights = {}
    for f in candidates:
        if f["height"] not in heights or (f.get("tbr") or 0) > (heights[f["height"]].get("tbr") or 0):
            heights[f["height"]] = f
    return {
        "id": info["id"],
        "title": info.get("title"),
        "channel": info.get("channel") or info.get("uploader"),
        "channel_id": info.get("channel_id") or info.get("uploader_id") or "",
        "channel_url": info.get("channel_url"),
        "duration": info.get("duration"),
        "views": info.get("view_count"),
        "upload_date": info.get("upload_date"),
        "age_text": _exact_age(info.get("upload_date")),
        "description": (info.get("description") or "")[:3000],
        "qualities": [
            {"height": h, "format_id": f["format_id"], "fps": f.get("fps"), "codec": f.get("vcodec")}
            for h, f in sorted(heights.items(), reverse=True)
        ],
        "audio_tracks": audio_tracks,
        "default_audio": _default_audio_id(audio_tracks),
        "subtitles": _subtitles(info),
    }


def subtitle_text(video_id: str, lang: str, auto: bool) -> str:
    key = (video_id, lang, auto)
    with _subtitle_lock:
        cached = _subtitle_cache.get(key)
        if cached and cached[0] > time.time():
            return cached[1]
        info = _video_info(video_id)
        url = _vtt_url(info, lang, auto)
        if not url:
            raise HTTPException(status_code=404, detail="Subtitle not found")
        try:
            with _jar_lock, yt_dlp.YoutubeDL(_ydl_opts(_YdlLogger(), use_cookies=True)) as ydl:
                text = ydl.urlopen(url).read().decode("utf-8", "replace")
        except (yt_dlp.utils.DownloadError, yt_dlp.networking.exceptions.RequestError) as e:
            raise HTTPException(status_code=502, detail=str(e))
        _subtitle_cache[key] = (time.time() + SUBTITLE_CACHE_TTL, text)
        return text


def check_ids(video_id: str, fmt_id: str | None = None) -> None:
    if not VIDEO_ID.fullmatch(video_id) or (fmt_id is not None and not FORMAT_ID.fullmatch(fmt_id)):
        raise HTTPException(status_code=404, detail="Not found")


def check_playlist_id(playlist_id: str) -> None:
    if not PLAYLIST_ID.fullmatch(playlist_id):
        raise HTTPException(status_code=404, detail="Playlist not found")


def _resolve_format(video_id: str, format_id: str, fresh: bool) -> dict:
    formats = _video_info(video_id, fresh=fresh).get("formats") or []
    fmt = next((f for f in formats if f.get("format_id") == format_id and _is_hls(f)), None)
    if fmt is None:
        raise HTTPException(status_code=404, detail="Format not found")
    return fmt


hls_streams = HlsStreams(_resolve_format)


def hls_selection(video_id: str, height: int | None, audio: str | None) -> tuple[dict, dict | None]:
    check_ids(video_id)
    formats = _video_info(video_id).get("formats") or []
    video_fmt = _pick_video(formats, height or DEFAULT_HEIGHT)
    if not video_fmt:
        raise HTTPException(status_code=404, detail="No playable HLS video format")
    if video_fmt.get("acodec") not in (None, "none"):
        return video_fmt, None
    return video_fmt, _audio_format(formats, audio)


def audio_selection(video_id: str, audio: str | None) -> dict:
    check_ids(video_id)
    formats = _video_info(video_id).get("formats") or []
    return _audio_format(formats, audio)


def download_audio(video_id: str, dest_dir: str) -> str:
    """Download the best audio-only stream into dest_dir and return the file path.
    yt-dlp rewrites the cookie file it is given, so the download works on a private copy of the jar.
    That keeps the shared _jar_lock free during a download that can take minutes."""
    check_ids(video_id)
    opts = {
        "quiet": True,
        "noplaylist": True,
        "format": "bestaudio[ext=webm]/bestaudio[ext=m4a]/bestaudio",
        "outtmpl": os.path.join(dest_dir, "audio.%(ext)s"),
    }
    if HAS_COOKIES:
        opts["cookiefile"] = os.path.join(dest_dir, "cookies.txt")
        with _jar_lock:
            shutil.copyfile(COOKIE_JAR, opts["cookiefile"])
    with yt_dlp.YoutubeDL(opts) as ydl:
        info = ydl.extract_info(f"https://www.youtube.com/watch?v={video_id}", download=True) or {}
        return ydl.prepare_filename(info)


def _audio_format(formats: list[dict], audio: str | None) -> dict:
    wanted = audio or _default_audio_id(_audio_tracks(formats))
    audio_fmt = next((f for f in formats if _is_audio_only(f) and f["format_id"] == wanted), None)
    if audio_fmt is None:
        raise HTTPException(status_code=404, detail="Audio track not found")
    return audio_fmt
