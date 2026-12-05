/**
 * Music playback engine: queue, shuffle, repeat, play counts, Media Session,
 * and the mini player, now-playing screen and add-to-playlist picker.
 * Uses its own <audio> element, separate from the video Player.
 */

const MusicPlayer = {
  audio: null,
  seekStepSeconds: 10,
  queue: [],
  sourceOrder: [], // Order the current list was started in; restored when shuffle is turned off
  index: -1,
  shuffleOn: false,
  repeatMode: 'off', // 'off', 'all', 'one'
  countedPlay: false,
  isSeeking: false,
  queueVisible: false,
  radioOn: false, // Set by Start radio; the Up Next list is then extended with related songs as it runs out
  radioExtending: false,
  radioCache: new Map(), // Key: track_id. Value: related tracks for that seed
  pickerToken: 0,
  wantPlaying: false, // True until the user or OS explicitly pauses; used by the lock-screen auto-resume guard
  lastHideTime: 0,
  autoResumedOnHide: false,
  lyricsVisible: false,
  lyricsToken: 0, // Bumped whenever the track changes so late lyric responses are ignored
  lyricsData: null, // Parsed result for the current track: { lines } | { plain } | { instrumental }
  lyricsSource: null, // 'ai' | 'lrclib' | null for the current track; Regenerate works for both
  lyricsTranslation: null, // { required, mode, lines } for the current track; null when there is no translation to show
  lyricsShowTranslation: false, // Whether the translation replaces the original lines; reset when the track changes
  lyricsRows: [],
  lyricsActive: -1,
  lyricsCache: new Map(), // Key: track_id. Value: API response { source, lyrics, translation }
  aiLyricsIcon: '<svg class="music-ai-icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path fill="currentColor" d="M12 2.5c.7 5.3 4.2 8.8 9.5 9.5-5.3.7-8.8 4.2-9.5 9.5-.7-5.3-4.2-8.8-9.5-9.5C7.8 11.3 11.3 7.8 12 2.5z"/></svg><span class="music-ai-emoji" aria-hidden="true">🎵</span>',

  init() {
    this.audio = new Audio();
    this.audio.preload = 'auto';

    this.audio.addEventListener('play', () => this.updatePlayUi());
    this.audio.addEventListener('pause', () => this.onAudioPause());
    this.audio.addEventListener('ended', () => this.onEnded());
    this.audio.addEventListener('timeupdate', () => this.onTimeUpdate());
    this.audio.addEventListener('seeked', () => this.notifyNativePlayback());
    this.audio.addEventListener('loadedmetadata', () => this.refreshProgress());
    this.audio.addEventListener('error', () => {
      if (!this.audio.getAttribute('src')) return;
      this.skipUnplayable();
    });

    document.addEventListener('visibilitychange', () => {
      if (document.hidden) this.lastHideTime = Date.now();
      else this.autoResumedOnHide = false;
    });
    window.addEventListener('pagehide', () => { this.lastHideTime = Date.now(); });

    document.getElementById('music-mini-open').addEventListener('click', () => this.openNow());
    document.getElementById('music-mini-prev').addEventListener('click', () => this.previous());
    document.getElementById('music-mini-toggle').addEventListener('click', () => this.togglePlay());
    document.getElementById('music-mini-next').addEventListener('click', () => this.next());
    document.getElementById('music-mini-close').addEventListener('click', () => this.stop());

    const miniProgress = document.getElementById('music-mini-progress');
    miniProgress.addEventListener('pointerdown', (event) => this.startProgressDrag(event));
    miniProgress.addEventListener('pointermove', (event) => this.moveProgressDrag(event));
    miniProgress.addEventListener('pointerup', (event) => this.endProgressDrag(event, true));
    miniProgress.addEventListener('pointercancel', (event) => this.endProgressDrag(event, false));
    document.getElementById('music-now-close').addEventListener('click', () => this.closeNow());
    document.getElementById('music-now-queue-toggle').addEventListener('click', () => this.toggleQueue());
    document.getElementById('music-now-toggle').addEventListener('click', () => this.togglePlay());
    document.getElementById('music-now-prev').addEventListener('click', () => this.previous());
    document.getElementById('music-now-next').addEventListener('click', () => this.next());
    document.getElementById('music-shuffle').addEventListener('click', () => this.toggleShuffle());
    document.getElementById('music-repeat').addEventListener('click', () => this.cycleRepeat());
    document.getElementById('music-now-favorite').addEventListener('click', () => this.toggleFavorite(this.current()));
    document.getElementById('music-now-lyrics-toggle').addEventListener('click', () => this.toggleLyrics());
    const regenerateButton = document.getElementById('music-now-regen');
    regenerateButton.innerHTML = this.aiLyricsIcon + '<span>Regenerate</span>';
    regenerateButton.addEventListener('click', () => this.regenerateLyrics());
    document.getElementById('music-now-translate').addEventListener('click', () => this.toggleTranslation());
    document.getElementById('music-now-add').addEventListener('click', () => this.openPicker(this.current()));
    document.getElementById('music-now-artist').addEventListener('click', () => this.openArtist());
    document.getElementById('music-now-radio').addEventListener('click', () => this.startRadio());
    // Phone back gesture closes the now-playing panel instead of leaving the page
    window.addEventListener('popstate', () => {
      if (this.isNowOpen()) this.closeNow({ fromHistory: true });
    });

    const seek = document.getElementById('music-seek');
    seek.addEventListener('input', () => {
      this.isSeeking = true;
      const duration = this.duration();
      document.getElementById('music-time-cur').textContent = this.formatTime((seek.value / 1000) * duration);
    });
    seek.addEventListener('change', () => {
      const duration = this.duration();
      if (duration > 0) this.audio.currentTime = (seek.value / 1000) * duration;
      this.isSeeking = false;
    });

    document.getElementById('music-picker-close').addEventListener('click', () => this.closePicker());
    document.getElementById('music-picker').addEventListener('click', (event) => {
      if (event.target.id === 'music-picker') this.closePicker();
    });
    document.getElementById('music-picker-new').addEventListener('submit', (event) => this.submitNewPlaylist(event));

    this.updateShuffleUi();
    this.updateRepeatUi();
  },

  // =========================================================
  // Public API
  // =========================================================
  // startIndex null picks a random track when shuffling; the chosen track
  // plays first and the rest of the list follows in random order.
  playList(tracks, startIndex = null, { shuffle = false } = {}) {
    if (!tracks || !tracks.length) return;
    if (Player.isActive) Player.stop();

    this.sourceOrder = tracks.slice();
    this.shuffleOn = shuffle;
    this.radioOn = false;
    const requested = startIndex ?? (shuffle ? Math.floor(Math.random() * tracks.length) : 0);
    let start = Math.min(Math.max(requested, 0), tracks.length - 1);
    if (shuffle) {
      const rest = tracks.filter((_, i) => i !== start);
      this.queue = [tracks[start], ...this.shuffleArray(rest)];
      start = 0;
    } else {
      this.queue = tracks.slice();
    }
    this.index = start;
    this.updateShuffleUi();
    this.loadCurrent(true);
  },

  pause() {
    this.requestPause();
  },

  // Every deliberate pause goes through here so onAudioPause does not auto-resume it
  requestPause() {
    this.wantPlaying = false;
    if (this.audio) this.audio.pause();
  },

  onAudioPause() {
    const hiding = document.hidden || Date.now() - this.lastHideTime < 1500;
    if (this.wantPlaying && hiding && !this.audio.ended && !this.autoResumedOnHide) {
      // Some mobile browsers pause audio when the screen locks; resume once so lock-screen playback continues
      this.autoResumedOnHide = true;
      this.audio.play().catch(() => {
        this.wantPlaying = false;
        this.updatePlayUi();
      });
      return;
    }
    this.updatePlayUi();
  },

  // Silences the outgoing track right away, so a slow import or stream never leaves the old song playing
  silenceAudio() {
    this.requestPause();
    this.destroyHls();
    this.audio.removeAttribute('src');
    this.audio.load();
  },

  stop() {
    if (!this.audio) return;
    this.silenceAudio();
    this.queue = [];
    this.sourceOrder = [];
    this.index = -1;
    this.radioOn = false;
    this.countedPlay = false;
    this.closePicker();
    this.closeNow();
    document.getElementById('music-mini').style.display = 'none';
    document.body.classList.remove('music-active');
    if ('mediaSession' in navigator) {
      navigator.mediaSession.metadata = null;
      navigator.mediaSession.playbackState = 'none';
    }
    if (window.MyTubeAndroid) {
      try { window.MyTubeAndroid.onPlaybackStopped(); } catch (e) {}
    }
    this.renderQueue();
  },

  enqueue(track, playNext = false) {
    if (!track) return;
    if (!this.queue.length) {
      this.playList([track], 0);
      return;
    }
    if (playNext) this.queue.splice(this.index + 1, 0, track);
    else this.queue.push(track);
    this.renderQueue();
    App.showToast(playNext ? 'Will play next' : 'Added to queue');
  },

  async toggleFavorite(track) {
    if (!track) return;
    try {
      const res = await api.setMusicFavorite(track.track_id, !track.favorite);
      track.favorite = !!res.favorite;
      this.updateFavoriteUi();
      window.dispatchEvent(new CustomEvent('mytube:music-changed', {
        detail: { trackId: track.track_id, favorite: track.favorite }
      }));
    } catch (err) {
      App.showToast('Could not update favorites');
    }
  },

  openPicker(track) {
    if (!track) return;
    this.pickerTrack = track;
    const token = ++this.pickerToken;
    document.getElementById('music-picker-title').textContent = 'Track options';
    const list = document.getElementById('music-picker-list');
    list.replaceChildren(
      this.pickerItem(track.favorite ? 'Remove from favorites' : 'Add to favorites', () => {
        this.toggleFavorite(track);
        this.closePicker();
      }),
      this.pickerItem('Play next', () => {
        this.enqueue(track, true);
        this.closePicker();
      }),
      this.pickerItem('Add to queue', () => {
        this.enqueue(track, false);
        this.closePicker();
      })
    );
    document.getElementById('music-picker').style.display = 'flex';
    this.loadPickerPlaylists(token);
  },

  // Opens the playlist-only picker for any YouTube video; the backend stores the video when it is added.
  openPlaylistPicker(track) {
    if (!track) return;
    this.pickerTrack = track;
    const token = ++this.pickerToken;
    document.getElementById('music-picker-title').textContent = 'Add to playlist';
    document.getElementById('music-picker-list').replaceChildren();
    document.getElementById('music-picker').style.display = 'flex';
    this.loadPickerPlaylists(token);
  },

  // =========================================================
  // Queue and playback
  // =========================================================
  current() {
    return this.queue[this.index] || null;
  },

  duration(track = this.current()) {
    if (Number.isFinite(this.audio.duration) && this.audio.duration > 0) return this.audio.duration;
    return (track && track.duration) || 0;
  },

  loadCurrent(autoplay) {
    const track = this.current();
    if (!track) return;
    this.silenceAudio();
    this.countedPlay = false;

    document.getElementById('music-mini').style.display = 'flex';
    document.body.classList.add('music-active');
    this.updateMeta(track);
    this.refreshProgress();
    this.renderQueue();

    if (track.radio && !track.imported) {
      this.importRadioTrack(track, autoplay);
      return;
    }
    this.attachSource(track.stream_url);
    this.audio.currentTime = 0;

    if (autoplay) {
      this.audio.play().catch((err) => this.onPlayError(err));
    } else {
      this.updatePlayUi();
    }
  },

  attachSource(url) {
    this.destroyHls();
    const needsHlsJs = url.includes('.m3u8')
      && window.Hls && window.Hls.isSupported()
      && !this.audio.canPlayType('application/vnd.apple.mpegurl');
    if (!needsHlsJs) {
      this.audio.src = url;
      return;
    }
    const hls = new window.Hls();
    this.hls = hls;
    hls.loadSource(url);
    hls.attachMedia(this.audio);
    hls.on(window.Hls.Events.ERROR, (event, data) => {
      if (!data.fatal) return;
      this.skipUnplayable();
    });
  },

  skipUnplayable() {
    App.showToast('Could not play this track');
    if (this.index + 1 < this.queue.length) {
      this.next();
      return;
    }
    this.updatePlayUi();
  },

  destroyHls() {
    if (!this.hls) return;
    this.hls.destroy();
    this.hls = null;
  },

  onPlayError(err) {
    if (err && err.name === 'AbortError') return;
    App.showToast('Could not play this track');
    this.updatePlayUi();
  },

  togglePlay() {
    if (!this.current()) return;
    if (this.audio.paused) {
      this.audio.play().catch((err) => this.onPlayError(err));
    } else {
      this.requestPause();
    }
  },

  next() {
    if (!this.queue.length) return;
    if (this.index + 1 < this.queue.length) {
      this.index++;
      this.loadCurrent(true);
    } else if (this.radioOn) {
      this.silenceAudio();
      this.extendRadio();
    } else {
      this.finishQueue();
    }
  },

  finishQueue() {
    if (this.repeatMode === 'all') {
      this.index = 0;
      this.loadCurrent(true);
    } else {
      this.requestPause();
      this.audio.currentTime = 0;
      this.refreshProgress();
    }
  },

  previous() {
    if (!this.queue.length) return;
    if (this.audio.currentTime > 3 || this.index === 0) {
      this.audio.currentTime = 0;
      return;
    }
    this.index--;
    this.loadCurrent(true);
  },

  onEnded() {
    if (this.repeatMode === 'one') {
      this.loadCurrent(true);
      return;
    }
    if (this.index + 1 < this.queue.length || this.repeatMode === 'all') {
      this.next();
      return;
    }
    this.updatePlayUi();
  },

  onTimeUpdate() {
    const track = this.current();
    if (!track) return;
    const duration = this.duration(track);
    // Count a play once the listener has heard half the track, or 30 seconds, whichever is less
    const threshold = duration > 0 ? Math.min(30, duration * 0.5) : 30;
    if (!this.countedPlay && this.audio.currentTime >= threshold) {
      this.countedPlay = true;
      this.recordPlay(track);
    }
    if (!this.isSeeking) this.refreshProgress();
    this.updateLyricsHighlight();
  },

  recordPlay(track) {
    api.recordMusicPlay(track.track_id)
      .then(() => {
        track.play_count = (track.play_count || 0) + 1;
        track.last_played_at = new Date().toISOString();
      })
      .catch((err) => console.warn('Failed to record play:', err));
  },

  // =========================================================
  // Shuffle and repeat
  // =========================================================
  toggleShuffle() {
    if (!this.queue.length) return;
    this.shuffleOn = !this.shuffleOn;
    const head = this.queue.slice(0, this.index + 1);
    let upcoming = this.queue.slice(this.index + 1);
    if (this.shuffleOn) {
      upcoming = this.shuffleArray(upcoming);
    } else {
      const rank = (track) => {
        const i = this.sourceOrder.findIndex((s) => s.track_id === track.track_id);
        return i < 0 ? Infinity : i;
      };
      upcoming = upcoming
        .map((track, i) => ({ track, i }))
        .sort((a, b) => (rank(a.track) - rank(b.track)) || (a.i - b.i))
        .map((entry) => entry.track);
    }
    this.queue = [...head, ...upcoming];
    this.updateShuffleUi();
    this.renderQueue();
  },

  cycleRepeat() {
    const order = ['off', 'all', 'one'];
    this.repeatMode = order[(order.indexOf(this.repeatMode) + 1) % order.length];
    this.updateRepeatUi();
  },

  shuffleArray(items) {
    const copy = items.slice();
    for (let i = copy.length - 1; i > 0; i--) {
      const j = Math.floor(Math.random() * (i + 1));
      [copy[i], copy[j]] = [copy[j], copy[i]];
    }
    return copy;
  },

  // =========================================================
  // UI: mini player, now-playing screen, queue
  // =========================================================
  updateMeta(track) {
    const art = track.image_url || '';
    document.getElementById('music-mini-title').textContent = track.title;
    document.getElementById('music-mini-artist').textContent = track.artist || '';
    document.getElementById('music-mini-art').src = art;
    document.getElementById('music-now-title').textContent = track.title;
    const nowArtist = document.getElementById('music-now-artist');
    nowArtist.textContent = track.artist || '';
    nowArtist.disabled = !track.artist;
    document.getElementById('music-now-art').src = art;
    this.updateFavoriteUi();

    if ('mediaSession' in navigator && typeof MediaMetadata !== 'undefined') {
      navigator.mediaSession.metadata = new MediaMetadata({
        title: track.title,
        artist: track.artist || '',
        album: track.source_group || '',
        artwork: art ? [{ src: art, sizes: '512x512', type: 'image/jpeg' }] : []
      });
    }
    this.resetLyrics();
  },

  // =========================================================
  // Lyrics (saved per track, from LRCLIB or AI; synced when available)
  // =========================================================
  toggleLyrics() {
    this.lyricsVisible = !this.lyricsVisible;
    const btn = document.getElementById('music-now-lyrics-toggle');
    btn.classList.toggle('active', this.lyricsVisible);
    btn.setAttribute('aria-pressed', String(this.lyricsVisible));
    document.getElementById('music-now-body').classList.toggle('lyrics-open', this.lyricsVisible);
    this.updateLyricsActions();
    if (this.lyricsVisible) this.loadLyrics();
  },

  resetLyrics() {
    this.lyricsToken++;
    this.lyricsShowTranslation = false;
    this.clearLyricsState();
    if (this.lyricsVisible) this.loadLyrics();
  },

  clearLyricsState() {
    this.lyricsData = null;
    this.lyricsSource = null;
    this.lyricsTranslation = null;
    this.lyricsActive = -1;
    this.lyricsRows = [];
    this.updateLyricsActions();
  },

  async loadLyrics() {
    const track = this.current();
    if (!track) return;
    const token = this.lyricsToken;
    this.clearLyricsState();
    this.showLyricsMessage('Loading lyrics...');

    let body;
    if (this.lyricsCache.has(track.track_id)) {
      body = this.lyricsCache.get(track.track_id);
    } else {
      try {
        body = await api.getMusicLyrics(track.track_id);
      } catch (err) {
        console.warn('Failed to load lyrics:', err);
        if (token === this.lyricsToken) {
          this.showLyricsMessage("Couldn't load lyrics. Try again later.", { label: 'Retry', onClick: () => this.loadLyrics() });
        }
        return;
      }
      this.cacheLyrics(track.track_id, body);
    }
    if (token !== this.lyricsToken) return;
    this.applyLyricsBody(body);
  },

  // regenerate replaces the current lyrics; on failure the previous lyrics are kept.
  async generateLyrics({ regenerate = false } = {}) {
    const track = this.current();
    if (!track) return;
    const token = this.lyricsToken;
    const previousData = this.lyricsData;
    const previousSource = this.lyricsSource;
    const previousTranslation = this.lyricsTranslation;
    this.clearLyricsState();
    this.showLyricsMessage(regenerate
      ? 'Regenerating lyrics with AI. This can take a few minutes.'
      : 'Generating lyrics with AI. This can take a few minutes.');

    try {
      const body = await api.generateMusicLyrics(track.track_id, { regenerate });
      this.cacheLyrics(track.track_id, body);
      if (token === this.lyricsToken) this.applyLyricsBody(body);
    } catch (err) {
      console.warn('Failed to generate lyrics:', err);
      if (token !== this.lyricsToken) return;
      if (regenerate && previousData) {
        this.lyricsSource = previousSource;
        this.lyricsTranslation = previousTranslation;
        this.showLyricsResult(previousData);
        App.showToast(err.message || 'Could not regenerate lyrics');
      } else {
        this.showLyricsMessage(err.message, { label: 'Try again', onClick: () => this.generateLyrics({ regenerate }) });
      }
    }
  },

  regenerateLyrics() {
    return this.generateLyrics({ regenerate: true });
  },

  cacheLyrics(trackId, body) {
    if (this.lyricsCache.size >= 200 && !this.lyricsCache.has(trackId)) {
      this.lyricsCache.delete(this.lyricsCache.keys().next().value);
    }
    this.lyricsCache.set(trackId, body);
  },

  applyLyricsBody(body) {
    this.lyricsSource = (body && body.source) || null;
    this.lyricsTranslation = (body && body.translation) || null;
    this.showLyricsResult(body ? body.lyrics : null);
  },

  // Regenerate works for AI and LRCLIB lyrics, since LRCLIB timing can drift. Translate applies whenever the saved translation needs one.
  updateLyricsActions() {
    const hasLyrics = this.lyricsVisible && !!this.lyricsData;
    const canRegenerate = hasLyrics && (this.lyricsSource === 'ai' || this.lyricsSource === 'lrclib');
    const canTranslate = hasLyrics && !!(this.lyricsTranslation && this.lyricsTranslation.required);
    const showingTranslation = canTranslate && this.lyricsShowTranslation;

    const translateButton = document.getElementById('music-now-translate');
    translateButton.hidden = !canTranslate;
    translateButton.classList.toggle('active', showingTranslation);
    translateButton.setAttribute('aria-pressed', String(showingTranslation));
    translateButton.querySelector('span').textContent = showingTranslation ? 'Original' : 'Translate';

    document.getElementById('music-now-regen').hidden = !canRegenerate;
    document.getElementById('music-now-lyrics-actions').hidden = !(canRegenerate || canTranslate);
    this.renderNowTitle(showingTranslation ? this.lyricsTranslation.title : null);
  },

  // While the translation is shown, the translated song title replaces the original, with Pinyin above it for Chinese.
  renderNowTitle(translatedTitle) {
    const titleElement = document.getElementById('music-now-title');
    if (!translatedTitle || !translatedTitle.vi) {
      const track = this.current();
      titleElement.textContent = track ? track.title : '';
      return;
    }
    const nodes = [];
    if (translatedTitle.pinyin) {
      const pinyin = document.createElement('span');
      pinyin.className = 'music-lyric-pinyin';
      pinyin.textContent = translatedTitle.pinyin;
      nodes.push(pinyin);
    }
    const vi = document.createElement('span');
    vi.className = 'music-lyric-translation';
    vi.textContent = translatedTitle.vi;
    nodes.push(vi);
    titleElement.replaceChildren(...nodes);
  },

  toggleTranslation() {
    this.lyricsShowTranslation = !this.lyricsShowTranslation;
    this.showLyricsResult(this.lyricsData);
  },

  showLyricsResult(result) {
    this.lyricsData = result;
    this.lyricsActive = -1;
    this.showLyrics(result);
    this.updateLyricsHighlight();
    this.updateLyricsActions();
  },

  // Each row shows the translation at the same index: Pinyin above the Vietnamese when the mode includes Pinyin.
  lyricRowNodes(line, index) {
    const translation = this.lyricsShowTranslation && this.lyricsTranslation && this.lyricsTranslation.required
      ? this.lyricsTranslation.lines[index]
      : null;
    if (!translation || !translation.vi) return [document.createTextNode(line.text || '\u00a0')];
    const nodes = [];
    if (translation.pinyin) {
      const pinyin = document.createElement('span');
      pinyin.className = 'music-lyric-pinyin';
      pinyin.textContent = translation.pinyin;
      nodes.push(pinyin);
    }
    const vi = document.createElement('span');
    vi.className = 'music-lyric-translation';
    vi.textContent = translation.vi;
    nodes.push(vi);
    return nodes;
  },

  showLyricsMessage(text, action = null) {
    const nodes = [];
    const message = document.createElement('div');
    message.className = 'music-lyric-message';
    message.textContent = text;
    nodes.push(message);
    if (action) {
      const button = document.createElement('button');
      button.type = 'button';
      button.className = 'music-lyric-action';
      button.textContent = action.label;
      button.addEventListener('click', action.onClick);
      nodes.push(button);
    }
    document.getElementById('music-now-lyrics').replaceChildren(...nodes);
  },

  showLyrics(result) {
    const panel = document.getElementById('music-now-lyrics');
    this.lyricsRows = [];
    if (!result) {
      const message = document.createElement('div');
      message.className = 'music-lyric-message';
      message.textContent = 'No synced lyrics found for this track';
      const button = document.createElement('button');
      button.type = 'button';
      button.className = 'music-ai-btn';
      button.innerHTML = this.aiLyricsIcon;
      button.title = 'Generate lyrics with AI';
      button.setAttribute('aria-label', 'Generate lyrics with AI');
      button.addEventListener('click', () => this.generateLyrics());
      return panel.replaceChildren(message, button);
    }
    if (result.instrumental) return this.showLyricsMessage('Instrumental');
    if (result.plain) {
      const plain = document.createElement('div');
      plain.className = 'music-lyric-plain';
      plain.textContent = result.plain;
      panel.replaceChildren(plain);
      return;
    }
    this.lyricsRows = result.lines.map((line, index) => {
      // A div rather than a button so the text stays selectable (buttons block selection in some browsers)
      const row = document.createElement('div');
      row.className = 'music-lyric-line';
      row.setAttribute('role', 'button');
      row.tabIndex = 0;
      row.replaceChildren(...this.lyricRowNodes(line, index));
      const seek = () => {
        // A drag-select over lyrics should not jump the playhead
        if (window.getSelection().toString()) return;
        this.audio.currentTime = line.time;
      };
      row.addEventListener('click', seek);
      row.addEventListener('keydown', (event) => {
        if (event.key !== 'Enter' && event.key !== ' ') return;
        event.preventDefault();
        seek();
      });
      return row;
    });
    panel.replaceChildren(...this.lyricsRows);
  },

  updateLyricsHighlight() {
    if (!this.lyricsVisible || !this.lyricsData || !this.lyricsData.lines) return;
    const { lines } = this.lyricsData;
    const now = this.audio.currentTime || 0;
    let active = -1;
    for (let i = 0; i < lines.length && lines[i].time <= now; i++) active = i;
    if (active === this.lyricsActive) return;
    this.lyricsActive = active;

    this.lyricsRows.forEach((row, i) => row.classList.toggle('active', i === active));
    const row = this.lyricsRows[active];
    if (!row) return;
    const panel = document.getElementById('music-now-lyrics');
    panel.scrollTo({ top: row.offsetTop - (panel.clientHeight - row.clientHeight) / 2, behavior: 'smooth' });
  },

  updateFavoriteUi() {
    const track = this.current();
    const favorite = !!(track && track.favorite);
    const btn = document.getElementById('music-now-favorite');
    btn.classList.toggle('active', favorite);
    btn.setAttribute('aria-pressed', String(favorite));
  },

  updatePlayUi() {
    const playing = !this.audio.paused && !this.audio.ended;
    const label = playing ? 'Pause' : 'Play';
    ['music-mini-toggle', 'music-now-toggle'].forEach((id) => {
      const btn = document.getElementById(id);
      btn.setAttribute('aria-label', label);
      btn.querySelector('.music-icon-play').style.display = playing ? 'none' : '';
      btn.querySelector('.music-icon-pause').style.display = playing ? '' : 'none';
    });
    if (playing) {
      this.wantPlaying = true;
      // Bind only while music is actually playing so a video's handlers are not replaced by a stray pause event
      this.bindMediaSession();
    }
    if ('mediaSession' in navigator) {
      navigator.mediaSession.playbackState = playing ? 'playing' : 'paused';
    }
    this.notifyNativePlayback();
  },

  refreshProgress() {
    const duration = this.duration();
    const current = this.audio.currentTime || 0;
    this.renderProgress(current, duration);

    if ('mediaSession' in navigator && typeof navigator.mediaSession.setPositionState === 'function' && duration > 0) {
      try {
        navigator.mediaSession.setPositionState({
          duration,
          playbackRate: this.audio.playbackRate || 1,
          position: Math.min(current, duration)
        });
      } catch (err) {
        console.warn('Failed to update media position:', err);
      }
    }
  },

  renderProgress(current, duration) {
    const percent = duration > 0 ? Math.min(current, duration) / duration * 100 : 0;
    const seek = document.getElementById('music-seek');
    seek.value = Math.round(percent * 10);
    document.getElementById('music-time-cur').textContent = this.formatTime(current);
    document.getElementById('music-time-dur').textContent = this.formatTime(duration);

    const bar = document.getElementById('music-mini-progress');
    bar.setAttribute('aria-valuenow', Math.round(percent));
    document.getElementById('music-mini-progress-fill').style.width = `${percent}%`;
  },

  progressTimeFromPointer(event) {
    const rect = document.getElementById('music-mini-progress').getBoundingClientRect();
    const ratio = Math.min(Math.max((event.clientX - rect.left) / rect.width, 0), 1);
    return ratio * this.duration();
  },

  startProgressDrag(event) {
    if (event.button !== 0 || !(this.duration() > 0)) return;
    event.currentTarget.setPointerCapture(event.pointerId);
    this.isSeeking = true;
    this.renderProgress(this.progressTimeFromPointer(event), this.duration());
  },

  moveProgressDrag(event) {
    if (!this.isSeeking) return;
    this.renderProgress(this.progressTimeFromPointer(event), this.duration());
  },

  endProgressDrag(event, commit) {
    if (!this.isSeeking) return;
    if (commit) this.audio.currentTime = this.progressTimeFromPointer(event);
    this.isSeeking = false;
    this.refreshProgress();
  },

  updateShuffleUi() {
    const btn = document.getElementById('music-shuffle');
    btn.classList.toggle('active', this.shuffleOn);
    btn.setAttribute('aria-pressed', String(this.shuffleOn));
  },

  updateRepeatUi() {
    const btn = document.getElementById('music-repeat');
    btn.classList.toggle('active', this.repeatMode !== 'off');
    btn.setAttribute('aria-label', `Repeat: ${this.repeatMode}`);
    document.getElementById('music-repeat-one').style.display = this.repeatMode === 'one' ? '' : 'none';
  },

  openNow() {
    if (!this.current()) return;
    document.getElementById('music-now').style.display = 'flex';
    this.updateFavoriteUi();
    this.renderQueue();
  },

  isNowOpen() {
    return document.getElementById('music-now').style.display !== 'none';
  },

  openNow() {
    if (!this.current()) return;
    // The history entry lets the back gesture close the panel; closeNow removes it again
    if (!this.isNowOpen()) history.pushState({ musicNow: true }, '');
    document.getElementById('music-now').style.display = 'flex';
    this.updateFavoriteUi();
    this.renderQueue();
  },

  openArtist() {
    const track = this.current();
    if (!track || !track.artist) return;
    this.closeNow({ keepHistory: true });
    window.location.hash = `#music/artist/${encodeURIComponent(track.artist)}`;
  },

  // keepHistory: the caller is about to change the route, so the entry is kept as a plain one instead of rewinding
  // fromHistory: the browser back gesture already removed the entry
  closeNow({ keepHistory = false, fromHistory = false } = {}) {
    const wasOpen = this.isNowOpen();
    this.queueVisible = false;
    document.getElementById('music-now').style.display = 'none';
    document.getElementById('music-now-body').style.display = '';
    document.getElementById('music-now-footer').style.display = '';
    document.getElementById('music-queue').style.display = 'none';
    if (!wasOpen || fromHistory || !history.state || !history.state.musicNow) return;
    if (keepHistory) history.replaceState(null, '');
    else history.back();
  },

  toggleQueue() {
    this.queueVisible = !this.queueVisible;
    document.getElementById('music-now-body').style.display = this.queueVisible ? 'none' : '';
    document.getElementById('music-now-footer').style.display = this.queueVisible ? 'none' : '';
    document.getElementById('music-queue').style.display = this.queueVisible ? 'block' : 'none';
    this.renderQueue();
  },

  // Radio tracks are YouTube videos, so each one imports before it plays (lyrics and play history need the stored video)
  toRadioTrack(video) {
    return {
      track_id: video.id,
      title: video.title,
      artist: video.channel || '',
      image_url: video.thumbnail || '',
      stream_url: `/api/yt/hls/${video.id}/audio.m3u8`,
      radio: true,
      imported: false,
    };
  },

  async fetchRadio(track) {
    const id = track.track_id;
    if (!this.radioCache.has(id)) {
      const res = await api.getYtRadio(id);
      this.radioCache.set(id, (res.videos || []).map((video) => this.toRadioTrack(video)));
    }
    return this.radioCache.get(id);
  },

  // Replaces the Up Next songs after the current one with related songs; the current song keeps playing
  async startRadio() {
    const track = this.current();
    if (!track) return;
    let related;
    try {
      related = await this.fetchRadio(track);
    } catch (err) {
      App.showToast('Could not start radio');
      return;
    }
    if (this.current() !== track) return;
    const upcoming = related
      .filter((item) => item.track_id !== track.track_id)
      .map((item) => ({ ...item }));
    if (!upcoming.length) {
      App.showToast('No related songs found');
      return;
    }
    this.queue = [...this.queue.slice(0, this.index + 1), ...upcoming];
    this.sourceOrder = this.queue.slice();
    this.radioOn = true;
    this.renderQueue();
    App.showToast('Radio started');
  },

  // Runs when radio is on and the Up Next list is exhausted: related songs of the last track are appended
  async extendRadio() {
    if (this.radioExtending) return;
    const track = this.current();
    if (!track) return;
    this.radioExtending = true;
    let fresh = [];
    try {
      const related = await this.fetchRadio(track);
      const known = new Set(this.queue.map((item) => item.track_id));
      fresh = related.filter((item) => !known.has(item.track_id)).map((item) => ({ ...item }));
    } catch (err) {
      console.warn('Failed to extend radio:', err);
    }
    this.radioExtending = false;
    if (this.current() !== track) return;
    if (!fresh.length) {
      this.finishQueue();
      return;
    }
    this.queue.push(...fresh);
    this.sourceOrder = this.queue.slice();
    this.index++;
    this.loadCurrent(true);
  },

  async importRadioTrack(track, autoplay) {
    try {
      await api.importYtVideo(track.track_id);
      track.imported = true;
    } catch (err) {
      App.showToast('Could not load this track');
      if (this.current() === track && this.index + 1 < this.queue.length) this.next();
      return;
    }
    if (this.current() === track) this.loadCurrent(autoplay);
  },

  renderQueue() {
    const list = document.getElementById('music-queue');
    if (!this.queueVisible) return;
    list.replaceChildren();

    const heading = document.createElement('div');
    heading.className = 'music-queue-title';
    heading.textContent = 'Up next';
    list.append(heading);

    this.queue.forEach((track, i) => {
      const row = document.createElement('div');
      row.className = 'music-queue-item' + (i === this.index ? ' current' : '');

      const info = this.buildQueueInfo(track, () => {
        this.index = i;
        this.loadCurrent(true);
      });
      row.append(info);

      if (i !== this.index) {
        if (i > this.index + 1) {
          row.append(this.queueActionButton('Move to top of queue', 'M12 4l-8 8h5v8h6v-8h5z', () => this.pumpUp(i)));
        }
        row.append(this.queueActionButton('Remove from queue', 'M19 6.41L17.59 5 12 10.59 6.41 5 5 6.41 10.59 12 5 17.59 6.41 19 12 13.41 17.59 19 19 17.59 13.41 12z', () => this.removeFromQueue(i)));
      }
      list.append(row);
    });
  },

  queueActionButton(label, iconPath, onClick) {
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'music-icon-btn';
    btn.setAttribute('aria-label', label);
    btn.title = label;
    btn.innerHTML = `<svg width="20" height="20" viewBox="0 0 24 24" fill="currentColor"><path d="${iconPath}"/></svg>`;
    btn.addEventListener('click', onClick);
    return btn;
  },

  buildQueueInfo(track, onClick) {
    const info = document.createElement('button');
    info.type = 'button';
    info.className = 'music-queue-info';
    info.addEventListener('click', onClick);
    const art = document.createElement('img');
    art.className = 'music-art music-queue-art';
    art.alt = '';
    art.loading = 'lazy';
    art.src = track.image_url || '';
    const text = document.createElement('div');
    text.className = 'music-queue-text';
    const title = document.createElement('div');
    title.className = 'music-queue-name';
    title.textContent = track.title;
    const artist = document.createElement('div');
    artist.className = 'music-queue-artist';
    artist.textContent = track.artist || '';
    text.append(title, artist);
    info.append(art, text);
    return info;
  },


  removeFromQueue(i) {
    if (i === this.index) return;
    this.queue.splice(i, 1);
    if (i < this.index) this.index--;
    this.renderQueue();
  },

  // Moves an upcoming song to the top of Up next, right after the current song
  pumpUp(i) {
    if (i <= this.index + 1 || i >= this.queue.length) return;
    const [track] = this.queue.splice(i, 1);
    this.queue.splice(this.index + 1, 0, track);
    this.renderQueue();
  },

  // =========================================================
  // Picker
  // =========================================================
  pickerItem(label, onClick) {
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'music-picker-item';
    btn.textContent = label;
    btn.addEventListener('click', onClick);
    return btn;
  },

  async loadPickerPlaylists(token) {
    const list = document.getElementById('music-picker-list');
    try {
      const data = await api.getMusicPlaylists();
      if (token !== this.pickerToken) return;
      (data.playlists || []).forEach((playlist) => {
        list.append(this.pickerItem(`${playlist.name} (${playlist.track_count})`, () => this.addToPlaylist(playlist)));
      });
    } catch (err) {
      if (token !== this.pickerToken) return;
      const note = document.createElement('div');
      note.className = 'music-picker-note';
      note.textContent = 'Could not load playlists';
      list.append(note);
    }
  },

  async addToPlaylist(playlist) {
    if (!this.pickerTrack) return;
    try {
      await api.addMusicPlaylistTrack(playlist.playlist_id, this.pickerTrack.track_id);
      App.showToast(`Added to ${playlist.name}`);
      this.closePicker();
    } catch (err) {
      App.showToast(err.message);
    }
  },

  async submitNewPlaylist(event) {
    event.preventDefault();
    const input = document.getElementById('music-picker-name');
    const name = input.value.trim();
    if (!name || !this.pickerTrack) return;
    try {
      const playlist = await api.createMusicPlaylist(name);
      await api.addMusicPlaylistTrack(playlist.playlist_id, this.pickerTrack.track_id);
      input.value = '';
      App.showToast(`Added to ${playlist.name}`);
      this.closePicker();
    } catch (err) {
      App.showToast(err.message);
    }
  },

  closePicker() {
    this.pickerToken++;
    this.pickerTrack = null;
    document.getElementById('music-picker').style.display = 'none';
    document.getElementById('music-picker-list').replaceChildren();
  },

  // Android wrapper app (MyTube/android): drives the background-playback service and lock-screen controls.
  notifyNativePlayback() {
    const bridge = window.MyTubeAndroid;
    const track = this.current();
    if (!bridge || !track) return;
    const num = (v) => (Number.isFinite(v) && v > 0 ? v : 0);
    const playing = !this.audio.paused && !this.audio.ended;
    try {
      bridge.onPlaybackStateWithQueue(
        playing,
        track.title || '',
        track.artist || '',
        track.image_url ? new URL(track.image_url, window.location.href).href : '',
        num(this.audio.currentTime),
        num(this.duration(track)),
        1,
        this.queue.length > 1
      );
    } catch (e) {}
  },

  nativeCommand(command, arg) {
    if (!this.current()) return;
    switch (command) {
      case 'play':
        this.audio.play().catch((err) => this.onPlayError(err));
        break;
      case 'pause':
        this.requestPause();
        break;
      case 'next':
        this.next();
        break;
      case 'previous':
        this.previous();
        break;
      case 'seekbackward':
        this.audio.currentTime = Math.max(0, this.audio.currentTime - this.seekStepSeconds);
        break;
      case 'seekforward':
        this.audio.currentTime = Math.min(this.duration(), this.audio.currentTime + this.seekStepSeconds);
        break;
      case 'seekto':
        if (Number.isFinite(arg)) this.audio.currentTime = arg;
        break;
    }
  },

  // =========================================================
  // Media Session (lock screen and notification controls)
  // =========================================================
  bindMediaSession() {
    if (!('mediaSession' in navigator)) return;
    const handlers = {
      play: () => this.audio.play().catch((err) => this.onPlayError(err)),
      pause: () => this.requestPause(),
      previoustrack: () => this.previous(),
      nexttrack: () => this.next(),
      seekbackward: (details) => { this.audio.currentTime = Math.max(0, this.audio.currentTime - (details.seekOffset || 10)); },
      seekforward: (details) => { this.audio.currentTime = Math.min(this.duration(), this.audio.currentTime + (details.seekOffset || 10)); },
      seekto: (details) => { if (details.seekTime != null) this.audio.currentTime = details.seekTime; }
    };
    Object.entries(handlers).forEach(([action, handler]) => {
      try {
        navigator.mediaSession.setActionHandler(action, handler);
      } catch (err) {
        // Action not supported by this browser
      }
    });
  },

  formatTime(seconds) {
    if (!Number.isFinite(seconds) || seconds < 0) seconds = 0;
    const total = Math.floor(seconds);
    const h = Math.floor(total / 3600);
    const m = Math.floor((total % 3600) / 60);
    const s = String(total % 60).padStart(2, '0');
    return h ? `${h}:${String(m).padStart(2, '0')}:${s}` : `${m}:${s}`;
  }
};

window.MusicPlayer = MusicPlayer;
