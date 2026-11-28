# mytube_live (PoC)

Standalone proof of concept for browsing and playing YouTube without an API key, using yt-dlp.

Capabilities under test:
- global search, with matching channels listed first. Results load more on scroll or with the "Load more" button
- channel pages: click any channel name to list its videos, with load more
- search inside a channel, with load more
- sort by upload date, view count, or duration (asc / desc). Channel pages sort by date, views, and duration; search sorts by relevance too
- tiles show duration, views, and relative upload age ("2 years ago"). The player shows an exact age ("2.4 years ago")
- "Up next" list under the player, from YouTube's related videos
- play with quality selection
- subtitle track selection (manual and auto-generated)
- audio track selection. The default track is "original" + "medium" if available, then any "medium" track, then the first track
- defaults match on server and client: quality is the highest height at or below 1080 (`DEFAULT_HEIGHT` in `app.py`). Audio prefers "original" + "medium", then "medium", then "original", then the first track. YouTube's HLS labels never say "medium", so on most videos the default is the "original" track
- playback starts from the HLS playlist without waiting for the metadata request. The first segment still waits for yt-dlp extraction (about 5s cold)
- the whole video is mirrored in the background, whether or not anyone is watching. The progress bar shows what the server has, not what the browser has buffered. Seeks inside the mirror are instant. A seek beyond it waits for that segment to download

## Requirements

- Python 3.10+
- Playback uses the MyTube web player, copied unchanged from `../frontend` (`static/js/player.js`, `static/css/style.css`, `static/js/hls.min.js`), with hls.js
- Playback is HLS only. yt-dlp lists the HLS renditions and the server serves YouTube's segments as they are. No ffmpeg is needed. H.264 tops out at 1080p, so higher resolutions are VP9 and aren't offered
- A JavaScript runtime `deno` on PATH plus `yt-dlp-ejs` (in requirements.txt). Without them YouTube returns only image formats for some videos and the video endpoint fails with "Requested format is not available".

## Run

Run these from the `mytube_live` folder so its own `.venv` is used:

```bash
python -m venv .venv
. .venv/bin/activate        # Windows: .venv\Scripts\activate
python -m pip install -r requirements.txt
python -m uvicorn app:app --host 127.0.0.1 --port 8100
```

Use `python -m uvicorn` rather than `uvicorn`: the `uvicorn.exe` launcher stores the absolute path of the Python that created the venv, so it breaks if the venv folder is moved or copied. Use `--host 0.0.0.0` only when other machines need access.

Search, channel browsing and playback work without cookies. Cookies are optional, for videos that need a signed-in session:

```bash
export MYTUBE_LIVE_COOKIES=/path/to/cookies.txt
```

When set, the server copies the export into a persistent cookie jar (`cookies-jar.txt` next to `app.py` by default, override with `MYTUBE_LIVE_COOKIE_JAR`). yt-dlp writes rotated cookies back into that jar after each request.

The jar is re-seeded from the export only when the jar is missing or the export file is newer than the jar. Keep the jar private (mode 600) and off the repo.


## Sorting and paging

- Channel "Latest", "Popular" and "Oldest" are YouTube's own feeds. Duration sorts and "views ascending" are computed by the server.
- Search "views" is YouTube's own sort. Date and duration sorts are computed by the server.
- Date and duration sorts (and in-channel search sorts) only cover the first 150 videos fetched for the query (`POOL_CAP` in `app.py`). Older or longer videos beyond that pool won't appear in those sorted results.
- Listings are scraped from YouTube's pages and continuation API. They fail soft if YouTube changes its markup. Results are cached for 20 minutes.

## Smoke test

```bash
python smoke_test.py http://127.0.0.1:8100 @vtv24
```

## Server cache

- When a video is first requested, the server registers its HLS renditions and downloads every segment from YouTube in the background, whether or not a client is watching. The cache is `./cache` next to `app.py`, override with `MYTUBE_LIVE_CACHE_DIR`. It is wiped on startup.
- A video that nobody has requested for 60 minutes (`IDLE_TTL` in `hls_cache.py`) is deleted. Total size is capped at 10 GiB (`MAX_BYTES`), and the least recently used videos are removed first.
- The player's seekbar shows the mirror from `/api/hls/{id}/coverage` as its track colour: red is the played position, light grey is cached on the server, dark grey is not yet cached. Seeks inside the mirror are served from disk. A seek beyond it makes the server fetch that segment first.
- Video is limited to H.264 renditions (up to 1080p), which is what the browser can decode for the mirror.
- The cache stores signed YouTube URLs. When YouTube rejects one (HTTP 401/403/410), the server re-extracts the video, at most once every 30 seconds per track.
- The home screen shows the cache's size on disk from `/api/cache`. It reaches 0 once every video has expired.
- If a track keeps failing, its downloads pause as a whole, starting at 2 seconds and doubling up to 30 seconds. One log line is printed per pause. The pause resets after the next successful segment.

## Notes

- The HLS playlists come from YouTube through the server, so the browser never talks to googlevideo directly. Bandwidth goes through the server.
- Subtitles are fetched as WebVTT and their timestamps are shifted to match the start offset.
- Known issue: YouTube's caption endpoint rate-limits (HTTP 429) the server IP after bursts of requests. The subtitle endpoint returns 502 in that case. Not fixed yet.




Remove POC from server
sudo systemctl disable --now mytube-live-poc
sudo rm /etc/systemd/system/mytube-live-poc.service && sudo systemctl daemon-reload
sudo ufw delete allow 8100/tcp
rm -rf /home/xavie/mytube-live-poc