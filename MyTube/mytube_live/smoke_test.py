import json
import sys
import urllib.parse
import urllib.request

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8100"
CHANNEL = sys.argv[2] if len(sys.argv) > 2 else "@vtv24"
TIMEOUT = 180


def get(path, **params):
    url = BASE + path + ("?" + urllib.parse.urlencode(params) if params else "")
    with urllib.request.urlopen(url, timeout=TIMEOUT) as r:
        return r.read(), r.headers.get("Content-Type", "")


def get_json(path, **params):
    body, _ = get(path, **params)
    return json.loads(body)


def check(name, ok, detail=""):
    print(f"[{'PASS' if ok else 'FAIL'}] {name} {detail}")
    return ok


results = []

health = get_json("/api/health")
results.append(check("health", health["ok"] and health["ffmpeg"], f"yt-dlp {health['yt_dlp']} cookies={health['cookies']}"))

chan = get_json("/api/channel", ref=CHANNEL, limit=10)
videos = chan["videos"]
results.append(check("channel videos", len(videos) > 0, f"{chan['channel']['name']}: {len(videos)} videos"))
if not videos:
    sys.exit(1)
results.append(check("channel tiles carry views and age", all(v["age_text"] for v in videos) and any(v["views"] is not None for v in videos), ""))
page2 = get_json("/api/channel", ref=CHANNEL, offset=10, limit=10)
ids1 = {v["id"] for v in videos}
results.append(check("channel load more (offset)", chan["has_more"] and len(page2["videos"]) > 0 and not ids1 & {v["id"] for v in page2["videos"]}, f"{len(page2['videos'])} more"))
for sort in ("date_asc", "views_desc", "duration_desc"):
    sorted_chan = get_json("/api/channel", ref=CHANNEL, limit=5, sort=sort)
    results.append(check(f"channel sort={sort}", len(sorted_chan["videos"]) > 0, f"{len(sorted_chan['videos'])} results"))

first_word = "".join(ch for ch in videos[0]["title"].split()[0] if ch.isalnum())
chan_search = get_json("/api/channel/search", ref=CHANNEL, q=first_word, limit=10)
results.append(check("search in channel", len(chan_search["videos"]) > 0, f"q={first_word!r} -> {len(chan_search['videos'])}"))

global_search = get_json("/api/search", q="tin tức", limit=5)
results.append(check("global search", len(global_search["videos"]) > 0, f"{len(global_search['videos'])} results"))
results.append(check("search results carry channel_id", all(v["channel_id"] for v in global_search["videos"]), ""))
channels = get_json("/api/search/channels", q="tin tức")["channels"]
results.append(check("search returns channels", len(channels) > 0 and all(c["id"].startswith("UC") for c in channels), f"{len(channels)} channels"))
for sort in ("date_desc", "date_asc", "views_desc", "duration_desc"):
    sorted_search = get_json("/api/search", q="tin tức", limit=5, sort=sort)
    results.append(check(f"search sort={sort}", len(sorted_search["videos"]) > 0, f"{len(sorted_search['videos'])} results"))

meta = None
for candidate in videos:
    vid = candidate["id"]
    meta = get_json(f"/api/video/{vid}")
    if meta["audio_tracks"]:
        break
results.append(check("video qualities", len(meta["qualities"]) > 0, str([q["height"] for q in meta["qualities"]])))
results.append(check("audio tracks", len(meta["audio_tracks"]) > 0, str([t["label"] for t in meta["audio_tracks"]])))
related = get_json(f"/api/related/{vid}")["videos"]
results.append(check("up next (related)", len(related) > 0 and all(v["id"] != vid for v in related), f"{len(related)} videos"))
manual = [s for s in meta["subtitles"] if not s["auto"]]
auto = [s for s in meta["subtitles"] if s["auto"]]
results.append(check("subtitle list", len(meta["subtitles"]) > 0, f"manual={len(manual)} auto={len(auto)}"))

if meta["subtitles"]:
    pool = manual or auto
    sub = next((s for s in pool if s["lang"].startswith("en")), pool[0])
    try:
        body, ctype = get(f"/api/video/{vid}/subtitle", lang=sub["lang"], auto=str(sub["auto"]).lower(), start=30)
        results.append(check("subtitle VTT with offset", body.startswith(b"WEBVTT"), f"{sub['lang']} {len(body)} bytes"))
    except Exception as e:
        results.append(check("subtitle VTT with offset", False, f"{sub['lang']}: {e}"))

def head_bytes(path, n=400000, **params):
    url = BASE + path + "?" + urllib.parse.urlencode(params)
    with urllib.request.urlopen(url, timeout=TIMEOUT) as r:
        return r.read(n), r.headers.get("Content-Type")


for track in meta["audio_tracks"][:2]:
    head, ctype = head_bytes(f"/api/stream/{vid}", height=360, audio=track["format_id"], start=0)
    results.append(check(f"stream with audio {track['format_id']}", head[4:8] == b"ftyp" and ctype == "video/mp4", f"{track['label']}"))

height = meta["qualities"][0]["height"] if meta["qualities"] else 360
for h in (height, 360):
    head, ctype = head_bytes(f"/api/stream/{vid}", height=h, start=60)
    results.append(check(f"stream {h}p from 60s", head[4:8] == b"ftyp" and ctype == "video/mp4", f"{len(head)} bytes"))

print(f"\n{sum(results)}/{len(results)} checks passed")
sys.exit(0 if all(results) else 1)
