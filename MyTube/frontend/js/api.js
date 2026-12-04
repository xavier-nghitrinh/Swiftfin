/**
 * MyTube API Client
 * Wraps REST calls to /api endpoints
 */
const API_BASE = '/api';
const USER_ID_KEY = 'mytube.userId';

const api = {
  getUserId() {
    return localStorage.getItem(USER_ID_KEY);
  },

  setUser(user) {
    localStorage.setItem(USER_ID_KEY, user.user_id);
  },

  clearUser() {
    localStorage.removeItem(USER_ID_KEY);
  },

  /**
   * Sends X-MyTube-User on every /api request except /api/users*.
   * A 400/404 whose detail mentions the user means the stored user is invalid,
   * so 'mytube:user-invalid' is dispatched to return to user selection.
   */
  async request(path, options = {}) {
    const isUsersRoute = path.startsWith(`${API_BASE}/users`);
    const headers = new Headers(options.headers || {});
    const userId = this.getUserId();
    if (!isUsersRoute && userId) {
      headers.set('X-MyTube-User', userId);
    }

    const res = await fetch(path, { ...options, headers });

    if (!isUsersRoute && (res.status === 400 || res.status === 404)) {
      const body = await res.clone().json().catch(() => null);
      if (body && typeof body.detail === 'string' && /user/i.test(body.detail)) {
        window.dispatchEvent(new CustomEvent('mytube:user-invalid'));
      }
    }
    return res;
  },

  async getUsers() {
    const res = await this.request(`${API_BASE}/users`);
    if (!res.ok) throw new Error(`Failed to fetch users: ${res.statusText}`);
    return await res.json();
  },

  async createUser(name) {
    const res = await this.request(`${API_BASE}/users`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ name })
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) {
      throw new Error(typeof body.detail === 'string' ? body.detail : `Failed to create user: ${res.statusText}`);
    }
    return body;
  },

  async deleteUser(userId) {
    const res = await this.request(`${API_BASE}/users/${encodeURIComponent(userId)}`, { method: 'DELETE' });
    if (!res.ok) throw new Error(`Failed to delete user: ${res.statusText}`);
  },

  async getHomeFeed(limit = 50, offset = 0, unplayedOnly = true) {
    const params = new URLSearchParams({
      limit: limit.toString(),
      offset: offset.toString(),
      unplayed_only: unplayedOnly ? 'true' : 'false'
    });
    const res = await this.request(`${API_BASE}/home?${params}`);
    if (!res.ok) throw new Error(`Failed to fetch home feed: ${res.statusText}`);
    return await res.json();
  },

  async getVideoDetails(videoId) {
    const res = await this.request(`${API_BASE}/videos/${encodeURIComponent(videoId)}/details`);
    if (!res.ok) throw new Error(`Failed to fetch video details: ${res.statusText}`);
    return await res.json();
  },

  async getContinueWatching(limit = 10, mode = 'in_progress') {
    const params = new URLSearchParams({ limit: limit.toString(), mode });
    const res = await this.request(`${API_BASE}/home/continue-watching?${params}`);
    if (!res.ok) throw new Error(`Failed to fetch continue watching: ${res.statusText}`);
    return await res.json();
  },

  async getPlayback(videoId, audioStreamIndex = null, quality = null) {
    const params = new URLSearchParams();
    if (audioStreamIndex !== null && audioStreamIndex !== undefined) {
      params.set('audio_stream_index', audioStreamIndex);
    }
    if (quality) {
      params.set('quality', quality);
    }
    const qStr = params.toString();
    const url = `${API_BASE}/videos/${encodeURIComponent(videoId)}/playback${qStr ? '?' + qStr : ''}`;
    const res = await this.request(url);
    if (!res.ok) throw new Error(`Failed to fetch playback info: ${res.statusText}`);
    return await res.json();
  },

  async synthesizeSubtitle(videoId, subtitleIndex, subtitleLabel = '') {
    const res = await this.request(`${API_BASE}/videos/${encodeURIComponent(videoId)}/synthesize`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ subtitle_index: subtitleIndex, subtitle_label: subtitleLabel }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.detail || `AI synthesis failed: ${res.statusText}`);
    return body;
  },

  async getVideoAi(videoId) {
    const res = await this.request(`${API_BASE}/videos/${encodeURIComponent(videoId)}/ai`);
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.detail || `Failed to load AI chat: ${res.statusText}`);
    return body;
  },

  async askVideoQuestion(videoId, payload) {
    const res = await this.request(`${API_BASE}/videos/${encodeURIComponent(videoId)}/ai/questions`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.detail || `AI question failed: ${res.statusText}`);
    return body;
  },

  async transcribeAudio(audio) {
    const res = await this.request(`${API_BASE}/transcribe`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ audio }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.detail || `Transcription failed: ${res.statusText}`);
    return body;
  },

  async reportProgress(videoId, position, duration, syncToJellyfin = false) {
    try {
      const res = await this.request(`${API_BASE}/videos/${encodeURIComponent(videoId)}/progress`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ position, duration, sync_to_jellyfin: syncToJellyfin }),
        keepalive: true
      });
      return await res.json();
    } catch (e) {
      console.warn('Progress report failed:', e);
      return null;
    }
  },

  async markWatched(videoId) {
    const res = await this.request(`${API_BASE}/videos/${encodeURIComponent(videoId)}/watched`, {
      method: 'POST'
    });
    return await res.json();
  },

  async markUnwatched(videoId) {
    const res = await this.request(`${API_BASE}/videos/${encodeURIComponent(videoId)}/unwatched`, {
      method: 'POST'
    });
    return await res.json();
  },


  async getYt(path, params = {}) {
    const qs = new URLSearchParams(params);
    const res = await this.request(`${API_BASE}/yt${path}?${qs}`);
    if (!res.ok) throw new Error(`YouTube request failed: ${res.statusText}`);
    return await res.json();
  },

  searchYtVideos(q, { sort = 'relevance', offset = 0, limit = 20 } = {}) {
    return this.getYt('/search', { q, sort, offset, limit });
  },

  searchYtChannels(q) {
    return this.getYt('/search/channels', { q });
  },

  searchYtPlaylists(q) {
    return this.getYt('/search/playlists', { q });
  },

  getYtChannel(ref, { sort = 'date_desc', offset = 0, limit = 30 } = {}) {
    return this.getYt('/channel', { ref, sort, offset, limit });
  },

  getYtChannelPlaylists(ref) {
    return this.getYt('/channel/playlists', { ref });
  },

  getYtRelated(videoId) {
    return this.getYt(`/related/${encodeURIComponent(videoId)}`);
  },

  getYtRadio(videoId) {
    return this.getYt(`/radio/${encodeURIComponent(videoId)}`);
  },

  async getYtPlaylist(playlistId, { offset = 0, limit = 50 } = {}) {
    const params = new URLSearchParams({ offset, limit });
    const res = await this.request(`${API_BASE}/yt/playlist/${encodeURIComponent(playlistId)}?${params}`);
    if (!res.ok) throw new Error(`Failed to fetch playlist: ${res.statusText}`);
    return await res.json();
  },

  async getYtSubscriptions() {
    const res = await this.request(`${API_BASE}/yt/subscriptions`);
    if (!res.ok) throw new Error(`Failed to fetch subscriptions: ${res.statusText}`);
    return await res.json();
  },

  async getChannelFilter(channelId) {
    const res = await this.request(`${API_BASE}/yt/channels/${encodeURIComponent(channelId)}/filter`);
    if (!res.ok) throw new Error(`Failed to fetch channel filter: ${res.statusText}`);
    return await res.json();
  },

  async saveChannelFilter(channelId, filter) {
    const res = await this.request(`${API_BASE}/yt/channels/${encodeURIComponent(channelId)}/filter`, {
      method: 'PUT',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(filter)
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(typeof body.detail === 'string' ? body.detail : `Failed to save channel filter: ${res.statusText}`);
    return body;
  },

  async subscribeYt(kind, sourceId, meta = {}) {
    const res = await this.request(`${API_BASE}/yt/subscriptions`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ kind, source_id: sourceId, ...meta })
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(typeof body.detail === 'string' ? body.detail : `Failed to subscribe: ${res.statusText}`);
    return body;
  },

  async unsubscribeYt(kind, sourceId) {
    const res = await this.request(`${API_BASE}/yt/subscriptions/${encodeURIComponent(kind)}/${encodeURIComponent(sourceId)}`, {
      method: 'DELETE'
    });
    if (!res.ok) throw new Error(`Failed to unsubscribe: ${res.statusText}`);
  },

  async syncYtPlaylist(sourceId) {
    const res = await this.request(`${API_BASE}/yt/subscriptions/playlist/${encodeURIComponent(sourceId)}/sync`, {
      method: 'POST'
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(typeof body.detail === 'string' ? body.detail : `Failed to sync: ${res.statusText}`);
    return body;
  },

  async importYtVideo(videoId) {
    const res = await this.request(`${API_BASE}/yt/video/${encodeURIComponent(videoId)}/import`, {
      method: 'POST'
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(typeof body.detail === 'string' ? body.detail : `Failed to load video: ${res.statusText}`);
    return body;
  },

  async getMoviesHome(filterType = 'all') {
    const params = new URLSearchParams({ filter_type: filterType });
    const res = await this.request(`${API_BASE}/movies/home?${params}`);
    if (!res.ok) throw new Error(`Failed to fetch movies home: ${res.statusText}`);
    return await res.json();
  },

  async getMovieDetail(movieId) {
    const res = await this.request(`${API_BASE}/movies/${encodeURIComponent(movieId)}`);
    if (!res.ok) throw new Error(`Failed to fetch movie detail: ${res.statusText}`);
    return await res.json();
  },

  async searchMovies(q = '') {
    const params = new URLSearchParams({ q });
    const res = await this.request(`${API_BASE}/movies/search?${params}`);
    if (!res.ok) throw new Error(`Failed to search movies: ${res.statusText}`);
    return await res.json();
  },

  async searchShows(q = '') {
    const params = new URLSearchParams({ q });
    const res = await this.request(`${API_BASE}/shows/search?${params}`);
    if (!res.ok) throw new Error(`Failed to search shows: ${res.statusText}`);
    return await res.json();
  },

  async getShowsHome() {
    const res = await this.request(`${API_BASE}/shows/home`);
    if (!res.ok) throw new Error(`Failed to fetch shows home: ${res.statusText}`);
    return await res.json();
  },

  async getShowDetail(showId) {
    const res = await this.request(`${API_BASE}/shows/${encodeURIComponent(showId)}`);
    if (!res.ok) throw new Error(`Failed to fetch show detail: ${res.statusText}`);
    return await res.json();
  },

  async getMusicHome() {
    const res = await this.request(`${API_BASE}/music/home`);
    if (!res.ok) throw new Error(`Failed to fetch music home: ${res.statusText}`);
    return await res.json();
  },

  async getMusicTracks(q = '') {
    const params = new URLSearchParams({ q });
    const res = await this.request(`${API_BASE}/music/tracks?${params}`);
    if (!res.ok) throw new Error(`Failed to fetch tracks: ${res.statusText}`);
    return await res.json();
  },

  async getMusicArtists() {
    const res = await this.request(`${API_BASE}/music/artists`);
    if (!res.ok) throw new Error(`Failed to fetch artists: ${res.statusText}`);
    return await res.json();
  },

  async getMusicArtist(name) {
    const res = await this.request(`${API_BASE}/music/artists/${encodeURIComponent(name)}`);
    if (!res.ok) throw new Error(`Failed to fetch artist: ${res.statusText}`);
    return await res.json();
  },

  async getMusicCollections() {
    const res = await this.request(`${API_BASE}/music/collections`);
    if (!res.ok) throw new Error(`Failed to fetch collections: ${res.statusText}`);
    return await res.json();
  },

  async getMusicCollection(name) {
    const res = await this.request(`${API_BASE}/music/collections/${encodeURIComponent(name)}`);
    if (!res.ok) throw new Error(`Failed to fetch collection: ${res.statusText}`);
    return await res.json();
  },

  async getMusicCollectionById(playlistId) {
    const res = await this.request(`${API_BASE}/music/collections/by-id/${encodeURIComponent(playlistId)}`);
    if (!res.ok) throw new Error(`Failed to fetch collection: ${res.statusText}`);
    return await res.json();
  },

  async getMusicFavorites() {
    const res = await this.request(`${API_BASE}/music/favorites`);
    if (!res.ok) throw new Error(`Failed to fetch favorites: ${res.statusText}`);
    return await res.json();
  },

  async setMusicFavorite(trackId, favorite) {
    const res = await this.request(`${API_BASE}/music/tracks/${encodeURIComponent(trackId)}/favorite`, {
      method: 'PUT',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ favorite })
    });
    if (!res.ok) throw new Error(`Failed to update favorite: ${res.statusText}`);
    return await res.json();
  },

  async recordMusicPlay(trackId) {
    const res = await this.request(`${API_BASE}/music/tracks/${encodeURIComponent(trackId)}/played`, { method: 'POST' });
    if (!res.ok) throw new Error(`Failed to record play: ${res.statusText}`);
  },

  async getMusicLyrics(trackId) {
    const res = await this.request(`${API_BASE}/music/tracks/${encodeURIComponent(trackId)}/lyrics`);
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(typeof body.detail === 'string' ? body.detail : `Failed to load lyrics: ${res.statusText}`);
    return body;
  },

  async generateMusicLyrics(trackId, { regenerate = false } = {}) {
    const query = regenerate ? '?regenerate=true' : '';
    const res = await this.request(`${API_BASE}/music/tracks/${encodeURIComponent(trackId)}/lyrics/generate${query}`, { method: 'POST' });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(typeof body.detail === 'string' ? body.detail : `AI lyrics failed: ${res.statusText}`);
    return body;
  },

  async getMusicPlaylists() {
    const res = await this.request(`${API_BASE}/music/playlists`);
    if (!res.ok) throw new Error(`Failed to fetch playlists: ${res.statusText}`);
    return await res.json();
  },

  async getMusicPlaylist(playlistId) {
    const res = await this.request(`${API_BASE}/music/playlists/${encodeURIComponent(playlistId)}`);
    if (!res.ok) throw new Error(`Failed to fetch playlist: ${res.statusText}`);
    return await res.json();
  },

  async createMusicPlaylist(name) {
    const res = await this.request(`${API_BASE}/music/playlists`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ name })
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(typeof body.detail === 'string' ? body.detail : `Failed to create playlist: ${res.statusText}`);
    return body;
  },

  async renameMusicPlaylist(playlistId, name) {
    const res = await this.request(`${API_BASE}/music/playlists/${encodeURIComponent(playlistId)}`, {
      method: 'PUT',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ name })
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(typeof body.detail === 'string' ? body.detail : `Failed to rename playlist: ${res.statusText}`);
    return body;
  },

  async deleteMusicPlaylist(playlistId) {
    const res = await this.request(`${API_BASE}/music/playlists/${encodeURIComponent(playlistId)}`, { method: 'DELETE' });
    if (!res.ok) throw new Error(`Failed to delete playlist: ${res.statusText}`);
  },

  async addMusicPlaylistTrack(playlistId, trackId) {
    const res = await this.request(`${API_BASE}/music/playlists/${encodeURIComponent(playlistId)}/tracks`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ track_id: trackId })
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(typeof body.detail === 'string' ? body.detail : `Failed to add track: ${res.statusText}`);
    return body;
  },

  async removeMusicPlaylistItem(playlistId, itemId) {
    const res = await this.request(`${API_BASE}/music/playlists/${encodeURIComponent(playlistId)}/items/${encodeURIComponent(itemId)}`, { method: 'DELETE' });
    if (!res.ok) throw new Error(`Failed to remove track: ${res.statusText}`);
  },

  async getStats() {
    const res = await this.request(`${API_BASE}/stats`);
    if (!res.ok) throw new Error(`Failed to fetch stats: ${res.statusText}`);
    return await res.json();
  },

  async triggerScan() {
    const res = await this.request(`${API_BASE}/admin/scan`, { method: 'POST' });
    return await res.json();
  }
};
