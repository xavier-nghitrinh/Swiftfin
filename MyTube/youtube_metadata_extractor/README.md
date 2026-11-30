# YouTube Metadata Extractor

Keeps the `yt_channels`, `yt_playlists`, `yt_videos` and `yt_playlist_items` tables up to date for every channel and playlist that any MyTube user subscribes to (`user_yt_subscriptions`). The Home feed and the Music tab read these tables.

Adding a playlist to Music immediately imports up to 200 accessible entries using flat metadata, without per-video detail requests. The scheduled extractor subsequently refreshes the playlist and fills in missing details.

## Run

Run from the `MyTube` folder, using the backend virtualenv:

```powershell
.\.venv\Scripts\python.exe -m youtube_metadata_extractor --once
```

Continuous mode (default interval 2 hours):

```powershell
.\.venv\Scripts\python.exe -m youtube_metadata_extractor
.\.venv\Scripts\python.exe -m youtube_metadata_extractor --interval 2
```

Options:

- `--once`: run a single sync and exit.
- `--interval`, `-i`: hours between runs (default `2.0`, minimum 60 seconds).
- `--channel-videos`: latest videos read per channel (default `30`).
- `--playlist-items`: maximum items read per playlist (default `200`).
- `--detail-fetches`: per-video detail requests per run, used only for videos with no upload date (default `100`).

Each source is synced in its own transaction. A failing channel or playlist is logged and skipped, and the run continues.

Titles are requested with yt-dlp's `youtube:lang=vi` option, so YouTube returns the Vietnamese title when one exists. Videos without a Vietnamese title keep YouTube's default title, usually English.

## Configuration

- `MYTUBE_DB_PATH`: SQLite database. Defaults to the same path the backend uses (`backend/config.py`).
- `MYTUBE_LIVE_COOKIES`: optional path to a Netscape cookies file. The extractor seeds the same cookie jar as the `/api/yt` routes (`data/yt_cookies.txt`, override with `MYTUBE_LIVE_COOKIE_JAR`).
- `yt-dlp` needs a JavaScript runtime for full YouTube format coverage. Install `deno` and make sure it is on `PATH`. Without it, yt-dlp logs a warning and some formats are missing.

## Scheduling (Linux, systemd)

No unit file is shipped. A minimal service needs only this `ExecStart` line, with `WorkingDirectory` set to the `MyTube` folder:

```ini
ExecStart=/path/to/MyTube/.venv/bin/python -m youtube_metadata_extractor --interval 2
```

Stop with SIGINT or SIGTERM. The loop exits after the current source finishes.
