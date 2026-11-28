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
- defaults match on server and client: quality is the highest height at or below 1080 (used when `height` is omitted from `/api/stream` or `/api/keyframe`), and audio uses the same rule above
- playback starts without waiting for the metadata request. The stream still waits for yt-dlp extraction (about 5s cold), so the saving is one extra round trip, not the extraction time
- the player shows "Server pulled from YouTube up to X", the duration ffmpeg has produced so far (from `/api/pull/{sid}`), and how far that is ahead of or behind playback. This is server progress, not the browser buffer bar, which only shows what the browser has received. Pulling pauses when the client stops reading and ffmpeg is killed when the client disconnects

## Requirements

- Python 3.10+
- `ffmpeg` on PATH (used to mux video and audio and to fragment MP4 for streaming)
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

## Notes

- Streams are piped through the server (`/api/stream/{id}`), so they work even when the browser can't reach googlevideo directly. Bandwidth goes through the server.
- The stream is not seekable on the server. Use "Start at" or change quality/audio to restart from a position. The native seek bar only works inside the buffered range.
- Subtitles are fetched as WebVTT and their timestamps are shifted to match the start offset.
- Known issue: YouTube's caption endpoint rate-limits (HTTP 429) the server IP after bursts of requests. The subtitle endpoint returns 502 in that case. Not fixed yet.




Remove POC from server
sudo systemctl disable --now mytube-live-poc
sudo rm /etc/systemd/system/mytube-live-poc.service && sudo systemctl daemon-reload
sudo ufw delete allow 8100/tcp
rm -rf /home/xavie/mytube-live-poc