# MyTube – Personalized YouTube Subscription & Direct Streamer

MyTube is a lightweight, self-hosted streaming front end. YouTube videos, search, channels and playlists stream live, and Movies and Shows come from Jellyfin. Nothing is downloaded to the server.

## Architecture

- **Backend:** FastAPI (Python 3.13) + SQLite. Runs locally on Windows PC (`http://localhost:8000`).
- **Database:** `data/mytube.db` inside the project by default (internal disk on the server). Override with `MYTUBE_DB_PATH`. The database is git-ignored (see [.gitignore](./.gitignore)), so it is never committed.
- **Media Engine:** Jellyfin server at `http://192.168.1.131:8096`.
- **YouTube:** Streamed live with `yt-dlp` (`backend/youtube/`). No YouTube files are stored on the server; subscriptions and metadata live in `data/mytube.db`.
- **Movies and Shows:** Served by Jellyfin from its own library.
- **Client:** Modern Progressive Web App (PWA) compatible with Desktop Chrome/Edge/Firefox, Android phones/tablets, and iPhone/iPad.

For Jellyfin credentials, user/library IDs, and migration steps, see [JELLYFIN_SETUP.md](./JELLYFIN_SETUP.md).

---

## Key Features

1. **YouTube Home Feed:**
   - Newest videos from the channels and playlists you subscribe to (`/api/yt/subscriptions`), read from the `yt_videos` metadata table.
   - Mixed chronologically by original YouTube upload date (`upload_date DESC`).
   - Auto-hides watched videos from feed once remaining playback time is **< 30 seconds**.
   - Filter chips: `Unwatched` vs `All Videos`.
   - **Continue Watching:** the 10 most recently watched YouTube videos that are started but not yet marked watched (`/api/home/continue-watching`). A tab switch shows **Recently Watched** instead (`?mode=recent`): every played YouTube video, finished or not. Both tabs stay available, and show an empty message when they have nothing.
   - **Add to playlist:** the tile menu of any YouTube video has "Add to playlist", which lists your Music playlists. Adding a video stores its metadata first, so any YouTube video can join a playlist, not only videos from your subscriptions.
      - The Apple TV app has the same Continue Watching / Recently Watched tabs and "Add to Playlist" action. It can only add to existing playlists, since creating one is done on the web.
   - **Play a YouTube URL:** paste a YouTube link into the search bar on the YouTube or Music tab to play it directly. The video is stored first, then opens on the watch page, which has an "Add to playlist" button. Share from another app (Android or an installed PWA) opens the same flow, and `?url=` or `?text=` on the server address does too.
   - **Channel filter:** set on a channel page, per user and per channel, and applied to that channel's videos on the Home feed. Options: video name contains keywords (case-insensitive, `|` means OR), min and max length in minutes, and min view count. Stored via `GET`/`PUT /api/yt/channels/{channel_id}/filter`.

2. **YouTube Search, Channels and Playlists:**
   - Search YouTube for videos, channels and playlists from the YouTube tab.
   - The top search box searches the panel you are on: YouTube, Movies and Shows (by title), or Music (songs). Click the microphone beside it to dictate a query: recording stops after 60 seconds or when you click again, and the transcript is added to the box for review. Press Enter to search. Dictation needs HTTPS or localhost in the browser.
   - Open a channel or playlist to subscribe or unsubscribe. Playlists can also be added to Music as collections, or added from Music > Collections by pasting a public YouTube playlist URL. Use a collection's more menu to sync it now or remove it. Playlist changes made on YouTube after it was added only appear once the `youtube_metadata_extractor` runs (every 2 hours by default), or after a manual "Sync now".
   - Adding a playlist imports up to 200 accessible videos immediately using flat metadata; the metadata extractor refreshes it later and fills in additional video details. An import failure is reported without adding the collection.

3. **Movies Browser:**
   - Filter chips: `Unwatched` (default) vs `All Videos`, shared with the YouTube Home Feed. Applies to the hero banner and every shelf; Continue Watching is always unwatched.

4. **High-Performance Player:**
   - **Direct Play from Jellyfin:** Client streams directly from Jellyfin without proxying media bytes through MyTube.
   - **Audio-Only Playback:** Select **Audio only** in the quality menu to stream the selected audio track without video.
   - **Multi-Audio Selector:** Shown only when both English and Vietnamese audio are available, so you can switch between them. Otherwise the default high-quality track plays with no selector.
   - **Subtitle Selector:** WebVTT captions from Jellyfin or YouTube, limited to English and Vietnamese (manual captions preferred over automatic ones), with an `Off` option. The button is hidden when neither language is available.
   - **AI Subtitle Synthesis and Chat:** The watch page shows an AI Chat panel. While a subtitle track is selected, **AI Synthesis** sends the complete track to Google Gemini (`GEMINI_MODEL`, default `gemini-3.5-flash-lite`) and shows a compact Markdown note in the subtitle's language. Once a saved note exists, the synthesis button is hidden; follow-up chat remains available. The note and chat expand within the page and use the main page scroller. Follow-up questions are answered from the same track, and the chat keeps the last 10 turns as context. Notes and chats are saved per user and per video, and they are removed when the item is removed during a Jellyfin sync. Set the `GEMINI_API_KEY` environment variable on the server; it is never stored in the repository. Rate limits and server errors are retried up to 3 times with exponential backoff. The chat box also has a microphone button: dictate a question (up to 60 seconds), review the transcript that is added to the box, then press Send. Speech-to-text uses the same Gemini model.
   - **Hold for 1.8x Speed:** Press and hold screen or mouse anywhere on the video for > 250ms to speed up to 1.8x with animated on-screen badge; restores previous speed on release.
   - **Swipe to Seek:** On touch, swipe right to jump forward or left to jump back 5 seconds (keyboard arrows, double-tap, and lock-screen seek also use 5 seconds).
   - **Speed Selector:** 1.0x to 2.0x.
   - **Shadow Boost:** The sun button in the player (Off / Low / Medium / High) lifts dark areas so detail is visible in bright surroundings, such as outdoors on a phone or tablet. It is a display-only filter that does not change the stream, and the choice is saved in this browser. iOS Safari ignores CSS/SVG filters on video, so on iPhone and iPad the same gamma curve is drawn through a WebGL canvas over the video (DRM-protected streams stay unboosted).
   - **Quality Selector:** 1080p to 144p (default 480p on phones, 1080p on other devices), with each option labeled by its estimated data use in MB per hour. Direct/original and audio-only don't show an estimate.
   - **Apple TV Player Options:** the swipe-down panel has short options: Subtitles (Off, en, vi), Audio (only when there is more than one language), Quality (1080p, or 4K when available), and Speed (1, 1.25, 1.5, 1.75, 2). Below the options, a Related carousel shows YouTube's related videos; selecting one plays it in place.
   - **Data Usage Readout:** Estimated data consumed since the current playback started, shown under the player. Not stored.
   - **Fullscreen Support:** Desktop Fullscreen API + iOS Safari WebKit fullscreen.
   - **Background Playback on Lock Screen:** Utilizes `MediaSession API` so audio/video continues playing until the end of the file when phone screen is locked.
   - **Automatic Progress Sync:** Position reported every 3 seconds to keep resume points.
   - **Up Next:** The Up Next list has a Related option that shows YouTube's related videos, newest first, so videos outside your subscriptions and current channel can appear. The Feed option keeps the subscribed-channel list. Tapping the channel name on an Up Next card opens that channel, and related and radio titles are requested in Vietnamese (`hl=vi`), so they show the Vietnamese translation when YouTube has one.

5. **Users & Subscriptions:**
   - Each user has their own watch progress and resume positions for YouTube videos, movies and episodes.
   - Channel and playlist subscriptions are per user; the home feed only shows videos from what you subscribe to. Search covers all of YouTube. Movies and shows are shared.

6. **Music Lyrics:**
   - The now-playing lyrics panel looks up each track in order: saved lyrics on the server, then LRCLIB (timestamped lyrics only; static text is ignored). A match is saved so later plays skip the lookup. If neither has timed lyrics, the panel offers AI generation. Lyrics are shared by all users, keyed by the track's YouTube ID.
   - If neither source has lyrics, the AI icon button downloads the track's audio with yt-dlp, transcribes it with Google Gemini (`GEMINI_TRANSCRIBE_MODEL`, default `gemini-3.5-transcribe`) using verbatim word timestamps. A second pass with `GEMINI_MODEL` receives the audio and the timed word list, and splits the words into lyric lines by meaning, grammar and pauses, rather than by pause length alone. It fixes typos and nonsense words using the surrounding context, adds punctuation, and adds any sections the transcript missed. Each line takes the start time of its first word, so timestamps are never invented for transcribed words. If that pass fails or returns something implausible, the lines fall back to grouping by sentence punctuation, pauses over 1.5 seconds, and a 12-word cap. Generation can take several minutes. The result is saved and shown. Tracks longer than 30 minutes are not supported by the transcription model.
   - **Regenerate** (bottom right of the lyrics, for AI and API lyrics) runs the pipeline again and replaces the saved lyrics only if it succeeds. Otherwise the previous lyrics stay.
   - Lyrics language is detected by `GEMINI_MODEL` during generation, and for LRCLIB lyrics when they are saved. Non-Vietnamese lyrics get a segment-by-segment Vietnamese translation, and Mandarin Chinese gets Pinyin plus Vietnamese on each line. The song title is translated along with the lyrics and replaces the original title while the translation is shown. The translation prompt picks Vietnamese pronouns from the song's context, using "tôi"/"bạn" only when nothing better fits. When a translation exists, a **Show translation** button switches the panel between the original and translated text while keeping the timestamps. Translations are saved in the database and reused; translations saved before the title was added are refreshed the next time they are read. Lyrics already in Vietnamese are marked as needing no translation, so the button stays hidden.
   - The Apple TV app has the same controls. Its translation view shows the original and translation side by side under the song title, and its lyrics screen shows the next song under the progress bar and has an Add to playlist button. The lyrics screen dims after 60 seconds with no remote input, and goes fully black (OLED off) 30 seconds later. Music keeps playing. Any remote touch or press wakes the screen, and that press does not also press the focused control. When no music has played for 10 minutes, the app lets tvOS sleep, which turns the TV off only if the Apple TV's own sleep settings allow it.
   - **Song Radio:** the web player's **Start radio** button and the Apple TV Radio control replace the songs after the current one with YouTube's similar songs, in YouTube's order. The current song keeps playing. On the web, radio songs stay in the one Up Next queue: each row can be removed, and a song further down can be moved to the top with its pump-up button. When the queue runs out, radio adds more similar songs. Apple TV can turn Radio off to restore the replaced queue. Radio songs are saved to the library before they play, since lyrics and play history need the stored track.
   - Uses `GEMINI_API_KEY` like the other AI features.

---

## How to Run

### Linux Server
Copy the `MyTube` folder into your Linux user's home directory, then run:
```bash
cd ~/MyTube
bash setup_linux.sh
```

The script creates a virtual environment, installs the requirements, prompts for Jellyfin settings, and installs/enables a systemd service running as your user. It stores service settings in `~/.config/mytube/mytube.env` with owner-only permissions. Leave the API-key prompt blank to use the value configured in `backend/config.py`.

Use `sudo systemctl status mytube` to check the service and `sudo journalctl -u mytube -f` to view its logs. The service listens on port `8000` by default; configure your firewall separately if clients need LAN access.

### Deploying changes to the kpserver MyTube instance

The production MyTube instance is on `192.168.1.108:11226`:

- SSH account: `xavie`
- Application directory: `/home/devmon/MyTube`
- systemd service: `mytube.service` (runs as `devmon`, listens on port `8000`)
- Local verification URL: `http://192.168.1.108:8000`

Never put SSH passwords, private keys, Jellyfin API keys, or other credentials in this README or in source control. The server's `xavie` account cannot write into `/home/devmon/MyTube`, and `sudo` may prompt for the account password. Do not assume passwordless sudo is configured: inspect access at the start of each deployment. A temporary deployment helper from a previous session may have been removed.

For a future code change, the developer/assistant should:

1. Make and review the change locally, run the focused tests and syntax/build checks, and identify the exact runtime files that need deployment.
2. Log in as `xavie`, verify the host and service, then stage only those changed files under `/home/xavie/mytube-audio-only-deploy`, preserving their paths relative to `MyTube` (for example, `backend/main.py` and `frontend/js/player.js`). Do not copy secrets, databases, virtual environments, caches, or the whole repository.
3. If `xavie` cannot install the staged files, ask the server owner to authorize a **temporary, narrowly scoped** root helper. The helper should install only the listed staged files into `/home/devmon/MyTube`, assign ownership to `devmon:devmon`, use normal non-executable file permissions, and restart `mytube.service`. Permit only that helper in a temporary `/etc/sudoers.d/` rule; validate the rule with `visudo` before using it. Never grant passwordless general-purpose shell, `cp`, `install`, or `systemctl` access.
4. Run the authorized helper, check `systemctl is-active mytube`, and verify the site/API plus the feature that changed. Check logs if the service fails to restart. Report whether deployment and verification succeeded.
5. Remove the staged copies and the temporary sudoers rule and helper, then verify the service is still active and the temporary access is gone. If elevated cleanup requires the owner, give them the exact cleanup commands instead of leaving temporary access in place.

The helper is deliberately created for each deployment from the actual changed-file list; do not treat a helper left by an earlier deployment as trusted or reusable without inspecting it.

Standing workflow for the assistant:

- When asked to deploy, do not ask again for the server's own deployment details. Use the SSH and sudo credentials the user supplies for that deployment session, pass them through environment variables or stdin, and never write them to files, the README, or source control.
- If AppArmor or another policy blocks writes to `/etc/sudoers.d/`, do not work around it. Run the pinned helper directly through `sudo` with the owner-approved password, then remove the helper and staged copies.
- After deployment, verify the 11 pinned hashes, `systemctl is-active mytube`, and the changed feature. Keep the pre-deploy backup under `/home/xavie/mytube-predeploy-backup/` for rollback.
- Frontend changes need `?v=` bumped in `index.html` and `CACHE_NAME` bumped in `sw.js`, so browsers pick up the new files.

### 1. Launch MyTube Server
Double-click `start_mytube.bat` or run:
```powershell
cd MyTube
.\.venv\Scripts\activate
uvicorn backend.main:app --host 0.0.0.0 --port 8000 --reload
```

### 2. Access Web UI / PWA
- **On this PC:** [http://localhost:8000](http://localhost:8000)
- **On Android / iPhone / iPad:** `http://<YOUR_PC_LAN_IP>:8000` (e.g., `http://192.168.1.100:8000`)
- On mobile browsers, tap **"Add to Home Screen"** to install as a full standalone app!

### 2b. Android App (background playback)
Chrome on Android only installs the PWA over HTTPS and pauses video when the screen locks or you switch apps. `MyTube/android/` is a thin WebView wrapper that loads the same web UI from the server, so web UI changes need no APK rebuild. It adds a media notification, lock-screen/Bluetooth controls, and keeps playback alive in the background.

Build (requires JDK 17 and the Android SDK; `local.properties` holds `sdk.dir`):
```powershell
cd MyTube\android
.\gradlew.bat assembleDebug
```
Install `app\build\outputs\apk\debug\app-debug.apk` on the phone (allow "Install unknown apps"). On first launch, enter the server address, e.g. `http://192.168.1.108:8000`. Long-press the app icon → **Change server** to edit it later.

Rebuild the APK only when the native wrapper changes. The web UI is served with `Cache-Control: no-cache`, so the WebView revalidates `index.html` on each launch and picks up a deploy without a rebuild. The web player talks to the wrapper through `window.MyTubeAndroid` (see `notifyNativePlayback` / `nativeCommand` in `frontend/js/player.js`).

The APK also accepts shared text (Share → MyTube in the YouTube app). `MainActivity` opens `<server>/?text=<shared text>` and the web app plays the first YouTube link in it. Sharing needs an APK built with this change.

Sharing to other devices:
- **Android, installed PWA (Chrome):** `manifest.json` declares a `share_target`, so after "Install app" MyTube appears in the share sheet. This is untested on the device.
- **iPhone / iPad home-screen app:** iOS has no Web Share Target, so use an iOS Shortcut: *Receive Share Sheet input* → *URL Encode* the text → *Open URLs* `https://<server>/?text=<encoded text>`.
- **Browsers:** for a direct link, open `<server>/?url=<YouTube URL>`.

### 3. Library Scan (Movies and Shows)
`POST /api/admin/scan` syncs the Movies and Shows libraries from Jellyfin into MyTube SQLite, and removes Movie and Show rows that are no longer in Jellyfin. YouTube data is not synced here; it comes from the `yt_*` tables, refreshed by the metadata extractor (section 4).

```bash
curl -X POST http://127.0.0.1:8000/api/admin/scan
```
```powershell
Invoke-RestMethod -Method Post -Uri http://127.0.0.1:8000/api/admin/scan
```

### 4. YouTube Streaming (`/api/yt`)
MyTube searches, browses and streams YouTube itself through `backend/youtube/`. It replaces the former separate `mytube_live` POC service, which is no longer deployed.

- Search and browse: `GET /api/yt/search?q=&sort=`, `GET /api/yt/search/channels?q=`, `GET /api/yt/channel?ref=&sort=`, `GET /api/yt/channel/search?ref=&q=`, `GET /api/yt/channel/playlists?ref=`, `GET /api/yt/playlist/{playlist_id}`, `GET /api/yt/related/{video_id}` (YouTube related videos, newest first), `GET /api/yt/radio/{video_id}` (YouTube Music radio for songs), `GET /api/yt/video/{video_id}`, `GET /api/yt/video/{video_id}/subtitle`.
- HLS: `GET /api/yt/hls/{video_id}/master.m3u8` (video), `GET /api/yt/hls/{video_id}/audio.m3u8` (audio only), plus the track playlists and segments under `/tracks/`.
- Subscriptions (per user, `X-MyTube-User` header): `GET /api/yt/subscriptions`, `POST /api/yt/subscriptions` with `{"kind": "channel" | "playlist", "source_id": "..."}`, `DELETE /api/yt/subscriptions/{kind}/{source_id}`, `POST /api/yt/subscriptions/playlist/{source_id}/sync` (re-reads a subscribed playlist from YouTube now).
- Music playlists add tracks by YouTube video id: `POST /api/music/playlists/{playlist_id}/tracks` with `{"track_id": "..."}`. The video's metadata is stored first if it is not already known (404 for playlists you do not own).
- Continue Watching: `GET /api/home/continue-watching?mode=in_progress|recent` (default `in_progress`).
- Playback: `GET /api/videos/{video_id}/playback?mode=video|audio` returns the HLS URL for YouTube ids. Progress and watched endpoints store YouTube progress with `media_type = 'youtube'`.

Subscribed channels and playlists are refreshed into `yt_channels`, `yt_playlists`, `yt_videos` and `yt_playlist_items` by the metadata extractor. See `youtube_metadata_extractor/README.md`:

```powershell
.\.venv\Scripts\python.exe -m youtube_metadata_extractor --once
```

Cookies for age-restricted or bot-checked videos are read from the `MYTUBE_LIVE_COOKIES` env var (name kept from the former POC; read by `backend/youtube/live.py`).
