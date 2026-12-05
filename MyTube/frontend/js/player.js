/**
 * MyTube Player Module
 * Inline YouTube-style video player streaming directly from Jellyfin
 * Features:
 *  - Direct MKV stream + hls.js fMP4 stream (for multi-audio switching) + iPad H.264 HLS
 *  - Multiple audio streams selector with real language names from .info.json
 *  - Custom WebVTT subtitle parser & single clean overlay renderer (no double subtitles)
 *  - Playback speed & Hold-to-speed x1.8 with badge
 *  - Brightness control (-3..+3): negative dims bright scenes, positive lifts dark detail (SVG gamma/gain filter)
 *  - Unified touch tap behavior on Android & iPhone (tap to show/hide controls, center button to play/pause)
 *  - Background playback on lockscreen (MediaSession API)
 *  - Auto-mark watched sync (< 30s remaining)
 */

const Player = {
  // Elements
  container: null,
  video: null,
  overlay: null,
  bottomBar: null,
  subtitleOverlay: null,
  seekbar: null,
  seekbarContainer: null,
  timeDisplay: null,
  playBtn: null,
  playIcon: null,
  qualityBtn: null,
  audioBtn: null,
  subBtn: null,
  speedBtn: null,
  shadowBtn: null,
  castBtn: null,
  fullscreenBtn: null,
  fullscreenIcon: null,
  qualityMenu: null,
  audioMenu: null,
  subMenu: null,
  speedMenu: null,
  shadowMenu: null,

  // State
  isActive: false,
  isPseudoFs: false,
  wantPlaying: false,
  currentQuality: 'direct',
  lastHideTime: 0,
  autoResumedOnHide: false,
  hlsInstance: null,
  currentVideo: null,
  playbackData: null,
  selectedAudioIndex: null,
  audioOnlyStartTime: 0,
  audioOnlyRequestId: 0,
  seekPreviewTime: null,
  selectedSubIndex: -1,
  currentSubMeta: null,
  subtitleCues: [],
  subtitleOffset: 0,
  subtitleFontScale: 1.2,
  basePlaybackRate: 1.0,
  shadowBoostLevels: {
    '-3': { exponent: 1, gain: 0.6 },
    '-2': { exponent: 1, gain: 0.75 },
    '-1': { exponent: 1, gain: 0.875 },
    '0': { exponent: 1, gain: 1 },
    '1': { exponent: 0.8, gain: 1 },
    '2': { exponent: 0.65, gain: 1 },
    '3': { exponent: 0.5, gain: 1 },
  },
  shadowBoostLevel: '0',
  shadowBoostStorageKey: 'mytube.player.brightness',
  shadowGl: null,
  isHoldingSpeed: false,
  justFinishedHold: false,
  isHoveringControls: false,
  lastPointerType: 'mouse',
  wasOverlayVisibleOnDown: true,
  holdTimer: null,
  progressSyncInterval: null,
  progressSyncInFlight: false,
  lastJellyfinProgressSync: 0,
  overlayHideTimeout: null,
  onWatchedAutoTriggered: null,
  dataUsageEl: null,
  consumedBytes: 0,
  lastUsageMediaTime: null,
  // Double-tap & Tap state
  doubleTapLeft: null,
  doubleTapRight: null,
  lastTapTime: 0,
  lastTapZone: null,
  singleTapTimer: null,
  consecutiveTapCount: 0,
  doubleTapIndicatorTimer: null,
  seekStepSeconds: 5,
  justSwiped: false,

  init() {
    this.container = document.getElementById('player-container');
    this.video = document.getElementById('video-player');
    this.overlay = document.getElementById('player-overlay');
    this.bottomBar = document.getElementById('player-bottom-bar');
    this.doubleTapLeft = document.getElementById('double-tap-left');
    this.doubleTapRight = document.getElementById('double-tap-right');
    this.subtitleOverlay = document.getElementById('player-subtitle-overlay');
    this.seekbar = document.getElementById('player-seekbar');
    this.seekbarContainer = this.seekbar ? this.seekbar.parentElement : null;
    this.timeDisplay = document.getElementById('player-time-display');
    this.playBtn = document.getElementById('player-play-btn');
    this.playIcon = document.getElementById('play-pause-icon');
    this.dataUsageEl = document.getElementById('player-data-usage');
    this.qualityBtn = document.getElementById('player-quality-btn');
    this.audioBtn = document.getElementById('player-audio-btn');
    this.subBtn = document.getElementById('player-sub-btn');
    this.speedBtn = document.getElementById('player-speed-btn');
    this.castBtn = document.getElementById('player-cast-btn');
    this.fullscreenBtn = document.getElementById('player-fullscreen-btn');
    this.fullscreenIcon = document.getElementById('fullscreen-icon');
    this.qualityMenu = document.getElementById('quality-menu');
    this.audioMenu = document.getElementById('audio-menu');
    this.subMenu = document.getElementById('sub-menu');
    this.speedMenu = document.getElementById('speed-menu');
    this.shadowBtn = document.getElementById('player-shadow-btn');
    this.shadowMenu = document.getElementById('shadow-menu');
    this.miniBar = document.getElementById('video-mini');
    this.miniProgress = document.getElementById('video-mini-progress');
    this.miniProgressFill = document.getElementById('video-mini-progress-fill');
    this.miniOpenBtn = document.getElementById('video-mini-open');
    this.miniArt = document.getElementById('video-mini-art');
    this.miniTitle = document.getElementById('video-mini-title');
    this.miniChannel = document.getElementById('video-mini-channel');
    this.miniToggleBtn = document.getElementById('video-mini-toggle');
    this.miniPlayIcon = document.getElementById('video-mini-play-icon');
    this.miniCloseBtn = document.getElementById('video-mini-close');

    let savedBrightness = null;
    try { savedBrightness = localStorage.getItem(this.shadowBoostStorageKey); } catch (e) {}
    this.setShadowBoost(savedBrightness, false);

    this.applySubtitleFontScale();
    this.bindEvents();
    this.setupExternalPlayback();
  },

  blessFromUserGesture() {
    // Unlock HTMLMediaElement user-gesture restrictions synchronously during tap
    if (!this.video || this.isActive) return;
    try {
      this.video.muted = false;
      this.video.load();
    } catch (e) {}
  },

  isIOSDevice() {
    const ua = navigator.userAgent || '';
    return /iPad|iPhone|iPod/.test(ua) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
  },

  isIOSOrSafari() {
    const ua = navigator.userAgent || '';
    const isSafari = /^((?!chrome|android).)*safari/i.test(ua);
    return this.isIOSDevice() || isSafari;
  },

  canPlayAV1() {
    if (!this.video || typeof this.video.canPlayType !== 'function') return false;
    const support = this.video.canPlayType('video/mp4; codecs="av01.0.05M.08"');
    return support === 'probably' || support === 'maybe';
  },

  bindEvents() {
    const togglePlay = (e) => {
      if (e) e.stopPropagation();
      if (this.justFinishedHold) return;
      if (this.video.paused) {
        this.wantPlaying = true;
        this.video.play().catch(console.warn);
      } else {
        this.wantPlaying = false;
        this.video.pause();
      }
    };

    // Bottom bar play/pause button always toggles immediately
    this.playBtn.addEventListener('click', togglePlay);
    this.miniToggleBtn.addEventListener('click', togglePlay);
    this.miniCloseBtn.addEventListener('click', () => this.stop());
    this.miniOpenBtn.addEventListener('click', () => {
      if (this.currentVideo) window.location.hash = `#watch/${encodeURIComponent(this.currentVideo.video_id)}`;
    });
    this.miniProgress.addEventListener('click', (e) => {
      const duration = this.getDuration();
      if (!this.isActive || duration <= 0) return;
      const rect = this.miniProgress.getBoundingClientRect();
      this.seekTo(((e.clientX - rect.left) / rect.width) * duration);
    });

    this.video.addEventListener('play', () => {
      this.wantPlaying = true;
      this.updatePlayState(true);
      this.updateMediaSessionPosition();
    });

    this.video.addEventListener('pause', () => {
      // Prevent unwanted interruption when pressing mobile Sleep/Lock button
      const isVisibilityAutoPause = (
        this.isActive &&
        this.wantPlaying &&
        !this.video.ended &&
        !this.autoResumedOnHide &&
        (document.hidden || (Date.now() - this.lastHideTime < 1500))
      );
      if (isVisibilityAutoPause) {
        this.autoResumedOnHide = true;
        this.video.play().then(() => {
          this.updatePlayState(true);
        }).catch(() => {
          setTimeout(() => {
            if (this.isActive && this.wantPlaying && this.video.paused) {
              this.video.play().catch(() => this.updatePlayState(false));
            }
          }, 80);
        });
        return;
      }
      this.updatePlayState(false);
    });

    this.video.addEventListener('ratechange', () => this.updateMediaSessionPosition());
    this.video.addEventListener('timeupdate', () => this.onTimeUpdate());
    this.video.addEventListener('loadedmetadata', () => this.onLoadedMetadata());
    this.video.addEventListener('ended', () => this.onEnded());
    this.video.addEventListener('error', (e) => this.onError(e));

    // Track screen lock / background transitions so browser auto-pause on <video> can be resumed immediately
    const recordHideState = () => {
      if (this.isActive && !this.video.paused) {
        this.wantPlaying = true;
        this.lastHideTime = Date.now();
        this.autoResumedOnHide = false;
      }
    };
    document.addEventListener('visibilitychange', () => {
      if (document.hidden) {
        recordHideState();
      } else {
        this.autoResumedOnHide = false;
      }
    });
    window.addEventListener('pagehide', recordHideState);

    // Attach native <track> ONLY when entering iOS native fullscreen so PC never shows duplicate subtitles
    this.video.addEventListener('webkitbeginfullscreen', () => {
      if (this.selectedSubIndex >= 0 && this.currentSubMeta) {
        this.attachNativeTrack(this.currentSubMeta);
      }
    });
    this.video.addEventListener('webkitendfullscreen', () => {
      this.removeNativeTracks();
    });

    this.seekbar.addEventListener('input', (e) => {
      e.stopPropagation();
      const dur = this.getDuration();
      const targetTime = (parseFloat(this.seekbar.value) / 100) * dur;
      if (Number.isFinite(targetTime)) {
        if (this.currentQuality === 'audio_only') {
          this.previewSeek(targetTime);
        } else {
          this.seekTo(targetTime);
        }
      }
      this.showOverlay();
    });
    this.seekbar.addEventListener('change', () => {
      if (this.currentQuality !== 'audio_only') return;
      const targetTime = (parseFloat(this.seekbar.value) / 100) * this.getDuration();
      this.seekTo(targetTime);
    });

    this.setupRotatedSeekbar();

    document.addEventListener('fullscreenchange', () => this.updateFullscreenIcon());
    document.addEventListener('webkitfullscreenchange', () => this.updateFullscreenIcon());
    window.addEventListener('resize', () => this.updatePseudoOrientation());
    window.addEventListener('orientationchange', () => {
      setTimeout(() => this.updatePseudoOrientation(), 60);
    });

    this.fullscreenBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      this.toggleFullscreen();
    });

    document.getElementById('player-center-zone').addEventListener('dblclick', (e) => {
      if (this.lastPointerType === 'mouse' && (e.target === document.getElementById('player-center-zone') || e.target === this.video)) {
        this.toggleFullscreen();
      }
    });

    if (this.qualityBtn) {
      this.qualityBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        this.toggleDropdown(this.qualityMenu, e.currentTarget);
      });
    }
    this.audioBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      this.toggleDropdown(this.audioMenu, e.currentTarget);
    });
    this.subBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      this.toggleDropdown(this.subMenu, e.currentTarget);
    });
    this.speedBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      this.toggleDropdown(this.speedMenu, e.currentTarget);
    });

    this.speedMenu.querySelectorAll('.menu-item').forEach((item) => {
      item.addEventListener('click', (e) => {
        e.stopPropagation();
        const speed = parseFloat(item.dataset.speed);
        this.setSpeed(speed);
        this.closeAllDropdowns();
      });
    });

    this.shadowBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      this.toggleDropdown(this.shadowMenu, e.currentTarget);
    });

    this.shadowMenu.querySelectorAll('.menu-item').forEach((item) => {
      item.addEventListener('click', (e) => {
        e.stopPropagation();
        this.setShadowBoost(item.dataset.level);
        this.closeAllDropdowns();
      });
    });

    // Desktop Mouse-only hover detection (ignores simulated touch mousemove on Android!)
    this.container.addEventListener('pointermove', (e) => {
      if (e.pointerType === 'mouse') {
        this.showOverlay();
      }
    });
    this.container.addEventListener('pointerenter', (e) => {
      if (e.pointerType === 'mouse') {
        this.showOverlay();
      }
    });
    this.container.addEventListener('pointerleave', (e) => {
      if (e.pointerType === 'mouse' && !this.video.paused && !this.hasOpenDropdown()) {
        this.hideOverlay();
      }
    });

    this.bottomBar.addEventListener('pointerenter', (e) => {
      if (e.pointerType === 'mouse') {
        this.isHoveringControls = true;
        if (this.overlayHideTimeout) clearTimeout(this.overlayHideTimeout);
      }
    });
    this.bottomBar.addEventListener('pointerleave', (e) => {
      if (e.pointerType === 'mouse') {
        this.isHoveringControls = false;
        this.showOverlay();
      }
    });

    // Unified Tap / Click / Double-Tap on video background
    this.container.addEventListener('click', (e) => {
      if (this.justFinishedHold || this.justSwiped) return;

      // Ignore clicks on control buttons, sliders, menus
      if (e.target.closest('button, input, .dropdown-menu, .overlay-bottom')) {
        return;
      }

      const rect = this.container.getBoundingClientRect();
      const relativeX = this.isPseudoLandscape()
        ? (e.clientY - rect.top) / (rect.height || 1)
        : (e.clientX - rect.left) / (rect.width || 1);

      let zone = 'center';
      if (relativeX < 0.38) {
        zone = 'left';
      } else if (relativeX > 0.62) {
        zone = 'right';
      }

      const now = Date.now();
      const timeSinceLastTap = now - this.lastTapTime;
      const maxInterval = (this.consecutiveTapCount > 0) ? 600 : 320;
      const isDoubleTap = (timeSinceLastTap < maxInterval && this.lastTapZone === zone && (zone === 'left' || zone === 'right'));

      if (isDoubleTap) {
        if (this.singleTapTimer) {
          clearTimeout(this.singleTapTimer);
          this.singleTapTimer = null;
        }

        if (this.consecutiveTapCount === 0) {
          this.consecutiveTapCount = 1;
        }
        this.consecutiveTapCount++;

        const step = this.seekStepSeconds;
        if (zone === 'left') {
          this.seekTo(this.getCurrentTime() - step);
        } else {
          this.seekTo(this.getCurrentTime() + step);
        }
        this.onTimeUpdate();

        this.showDoubleTapFeedback(zone);

        if (this.lastPointerType === 'touch') {
          this.hideOverlay();
        }

        this.lastTapTime = now;
        this.lastTapZone = zone;
        return;
      }

      // Center zone tap: execute immediately without delay
      if (zone === 'center') {
        if (this.singleTapTimer) {
          clearTimeout(this.singleTapTimer);
          this.singleTapTimer = null;
        }
        this.consecutiveTapCount = 0;
        this.lastTapTime = now;
        this.lastTapZone = 'center';

        if (this.lastPointerType === 'touch') {
          if (!this.wasOverlayVisibleOnDown) {
            this.showOverlay();
          } else {
            this.hideOverlay();
          }
        } else {
          togglePlay();
        }
        return;
      }

      // First tap in left or right zone: wait briefly for potential second tap
      if (this.singleTapTimer) {
        clearTimeout(this.singleTapTimer);
        this.singleTapTimer = null;
      }
      this.consecutiveTapCount = 0;
      this.lastTapTime = now;
      this.lastTapZone = zone;

      const wasVisible = this.wasOverlayVisibleOnDown;
      const pointerType = this.lastPointerType;

      this.singleTapTimer = setTimeout(() => {
        this.singleTapTimer = null;
        this.consecutiveTapCount = 0;

        if (pointerType === 'touch') {
          if (!wasVisible) {
            this.showOverlay();
          } else {
            this.hideOverlay();
          }
        } else {
          togglePlay();
        }
      }, 260);
    });

    this.setupHoldToSpeed();

    document.addEventListener('click', (e) => {
      if (!e.target.closest('.dropdown-menu') && !e.target.closest('.btn-icon')) {
        this.closeAllDropdowns();
      }
    });

    document.addEventListener('pointerdown', (e) => {
      if (this.hasOpenDropdown() && !e.target.closest('.dropdown-menu') && !e.target.closest('.btn-icon')) {
        this.closeAllDropdowns();
      }
    });

    document.addEventListener('keydown', (e) => {
      if (!this.isActive) return;
      if (document.activeElement && ['INPUT', 'TEXTAREA'].includes(document.activeElement.tagName)) return;

      if (e.key === ' ' || e.key === 'k') {
        e.preventDefault();
        togglePlay();
      } else if (e.key === 'ArrowLeft' || e.key === 'j') {
        e.preventDefault();
        this.seekTo(this.getCurrentTime() - this.seekStepSeconds);
        this.showOverlay();
      } else if (e.key === 'ArrowRight' || e.key === 'l') {
        e.preventDefault();
        this.seekTo(this.getCurrentTime() + this.seekStepSeconds);
        this.showOverlay();
      } else if (e.key === 'f') {
        e.preventDefault();
        this.toggleFullscreen();
      } else if (e.key === 'Escape' && this.isPseudoFs) {
        e.preventDefault();
        this.exitPseudoFullscreen();
      }
    });
  },

  setupRotatedSeekbar() {
    if (!this.seekbarContainer || !this.seekbar) return;
    let scrubbing = false;

    const scrubAt = (clientY) => {
      const rect = this.seekbar.getBoundingClientRect();
      if (!rect.height) return;
      const ratio = Math.max(0, Math.min(1, (clientY - rect.top) / rect.height));
      this.seekbar.value = (ratio * 100).toFixed(2);
      const dur = this.getDuration();
      if (dur > 0) {
        const targetTime = ratio * dur;
        if (this.currentQuality === 'audio_only') {
          this.previewSeek(targetTime);
        } else {
          this.seekTo(targetTime);
        }
      }
      this.showOverlay();
    };

    this.seekbarContainer.addEventListener('pointerdown', (e) => {
      if (!this.isPseudoLandscape()) return;
      e.stopPropagation();
      scrubbing = true;
      if (e.pointerId !== undefined && this.seekbarContainer.setPointerCapture) {
        try { this.seekbarContainer.setPointerCapture(e.pointerId); } catch (err) {}
      }
      scrubAt(e.clientY);
    });

    this.seekbarContainer.addEventListener('pointermove', (e) => {
      if (!scrubbing || !this.isPseudoLandscape()) return;
      e.stopPropagation();
      scrubAt(e.clientY);
    });

    const stopScrub = (e) => {
      if (!scrubbing) return;
      scrubbing = false;
      if (this.currentQuality === 'audio_only') {
        this.seekTo((parseFloat(this.seekbar.value) / 100) * this.getDuration());
      }
      if (e && e.pointerId !== undefined && this.seekbarContainer.releasePointerCapture) {
        try { this.seekbarContainer.releasePointerCapture(e.pointerId); } catch (err) {}
      }
    };
    this.seekbarContainer.addEventListener('pointerup', stopScrub);
    this.seekbarContainer.addEventListener('pointercancel', stopScrub);
  },

  setupExternalPlayback() {
    if (!this.castBtn || !this.video) return;

    // 1. Apple AirPlay / Wired External Display Target Picker
    if (window.WebKitPlaybackTargetAvailabilityEvent || typeof this.video.webkitShowPlaybackTargetPicker === 'function') {
      this.video.addEventListener('webkitplaybacktargetavailabilitychanged', (e) => {
        this.castBtn.style.display = (e.availability === 'available') ? 'flex' : 'none';
      });
    }

    // 2. W3C Remote Playback API (Chrome / Android Cast & External Receivers)
    if (this.video.remote && typeof this.video.remote.watchAvailability === 'function') {
      this.video.remote.watchAvailability((available) => {
        this.castBtn.style.display = available ? 'flex' : 'none';
      }).catch(() => {});
    }

    this.castBtn.addEventListener('click', (e) => {
      e.stopPropagation();
      if (typeof this.video.webkitShowPlaybackTargetPicker === 'function') {
        this.video.webkitShowPlaybackTargetPicker();
      } else if (this.video.remote && typeof this.video.remote.prompt === 'function') {
        this.video.remote.prompt().catch(console.warn);
      }
    });
  },

  showDoubleTapFeedback(zone) {
    const el = zone === 'left' ? this.doubleTapLeft : this.doubleTapRight;
    const otherEl = zone === 'left' ? this.doubleTapRight : this.doubleTapLeft;

    if (otherEl) {
      otherEl.classList.remove('active');
      otherEl.style.display = 'none';
    }

    if (el) {
      el.style.display = 'flex';
      el.classList.remove('active');
      void el.offsetWidth; // Force reflow to re-trigger animation
      el.classList.add('active');
    }

    if (this.doubleTapIndicatorTimer) {
      clearTimeout(this.doubleTapIndicatorTimer);
    }
    this.doubleTapIndicatorTimer = setTimeout(() => {
      if (el) {
        el.classList.remove('active');
        el.style.display = 'none';
      }
      this.consecutiveTapCount = 0;
    }, 650);
  },

  // Horizontal swipe on touch seeks like double-tap; in pseudo-landscape the on-screen axis is rotated, matching the tap zones
  handleSwipe(dx, dy) {
    const pseudo = this.isPseudoLandscape();
    const along = pseudo ? dy : dx;
    const across = pseudo ? dx : dy;
    if (Math.abs(along) < 50 || Math.abs(along) < Math.abs(across) * 1.5) return;

    const forward = along > 0;
    this.seekTo(this.getCurrentTime() + (forward ? this.seekStepSeconds : -this.seekStepSeconds));
    this.onTimeUpdate();
    this.showDoubleTapFeedback(forward ? 'right' : 'left');
    this.justSwiped = true;
    this.hideOverlay();
  },

  setupHoldToSpeed() {
    let isPointerDown = false;
    let startX = 0;
    let startY = 0;

    // Completely block native context menus on player to prevent Android's
    // video menu popup ("stream.mkv", "download video", "copy frame") from interrupting hold speed
    const blockContextMenu = (e) => {
      e.preventDefault();
      e.stopPropagation();
      return false;
    };

    this.container.addEventListener('contextmenu', blockContextMenu, { capture: true });
    this.video.addEventListener('contextmenu', blockContextMenu, { capture: true });
    window.addEventListener('contextmenu', (e) => {
      if (this.container && (this.container === e.target || this.container.contains(e.target))) {
        blockContextMenu(e);
      }
    }, { capture: true });

    const startHold = (e) => {
      if (e.button && e.button !== 0) return; // Ignore right-click
      this.justSwiped = false;
      this.lastPointerType = e.pointerType || 'mouse';
      this.wasOverlayVisibleOnDown = this.overlay.classList.contains('show');

      if (
        e.target.closest('.overlay-bottom') ||
        e.target.closest('.dropdown-menu')
      ) {
        return;
      }

      isPointerDown = true;
      this.justFinishedHold = false;
      startX = e.clientX || 0;
      startY = e.clientY || 0;

      // Capture pointer so Android doesn't hijack touch for gestures/context menu
      if (e.pointerId !== undefined && this.container.setPointerCapture) {
        try {
          this.container.setPointerCapture(e.pointerId);
        } catch (err) {}
      }

      if (this.holdTimer) clearTimeout(this.holdTimer);
      this.holdTimer = setTimeout(() => {
        if (isPointerDown && !this.video.paused) {
          // Cancel any pending single-tap action
          if (this.singleTapTimer) {
            clearTimeout(this.singleTapTimer);
            this.singleTapTimer = null;
          }
          this.isHoldingSpeed = true;
          this.video.playbackRate = 1.8;
          if (navigator.vibrate) {
            try { navigator.vibrate(25); } catch (vErr) {}
          }
        }
      }, 240);
    };

    const endHold = (e) => {
      const isTouchRelease = Boolean(e) && e.type === 'pointerup' && isPointerDown
        && !this.isHoldingSpeed && this.lastPointerType === 'touch';
      isPointerDown = false;
      if (this.holdTimer) {
        clearTimeout(this.holdTimer);
        this.holdTimer = null;
      }
      if (e && e.pointerId !== undefined && this.container.releasePointerCapture) {
        try {
          this.container.releasePointerCapture(e.pointerId);
        } catch (err) {}
      }
      if (isTouchRelease) {
        this.handleSwipe(e.clientX - startX, e.clientY - startY);
      }
      if (this.isHoldingSpeed) {
        this.isHoldingSpeed = false;
        this.justFinishedHold = true;
        this.video.playbackRate = this.basePlaybackRate;
        setTimeout(() => {
          this.justFinishedHold = false;
        }, 120);
      }
    };

    const onPointerMove = (e) => {
      if (!isPointerDown) return;
      if (!this.isHoldingSpeed) {
        const dx = Math.abs((e.clientX || 0) - startX);
        const dy = Math.abs((e.clientY || 0) - startY);
        if (dx > 12 || dy > 12) {
          if (this.holdTimer) {
            clearTimeout(this.holdTimer);
            this.holdTimer = null;
          }
        }
      }
    };

    this.container.addEventListener('pointerdown', startHold);
    this.container.addEventListener('pointerup', endHold);
    this.container.addEventListener('pointercancel', endHold);
    this.container.addEventListener('pointermove', onPointerMove);
    this.container.addEventListener('pointerleave', (e) => {
      if (e.pointerType === 'mouse') {
        endHold(e);
      }
    });
  },

  destroyHls() {
    if (this.hlsInstance) {
      try {
        this.hlsInstance.destroy();
      } catch (e) {
        console.warn(e);
      }
      this.hlsInstance = null;
    }
  },

  getDuration() {
    if (this.currentQuality === 'audio_only') {
      const audioDuration = Number(this.playbackData?.duration ?? this.currentVideo?.duration ?? 0);
      return Number.isFinite(audioDuration) && audioDuration > 0 ? audioDuration : 0;
    }

    const nativeDuration = this.video?.duration;
    if (Number.isFinite(nativeDuration) && nativeDuration > 0) return nativeDuration;

    const fallbackDuration = Number(this.playbackData?.duration ?? this.currentVideo?.duration ?? 0);
    return Number.isFinite(fallbackDuration) && fallbackDuration > 0 ? fallbackDuration : 0;
  },

  getCurrentTime() {
    const nativeTime = Number(this.video?.currentTime);
    const currentTime = Number.isFinite(nativeTime) && nativeTime > 0 ? nativeTime : 0;
    if (this.currentQuality !== 'audio_only') return currentTime;
    const audioTime = this.audioOnlyStartTime + currentTime;
    const duration = this.getDuration();
    return duration > 0 ? Math.min(audioTime, duration) : audioTime;
  },

  previewSeek(time) {
    const duration = this.getDuration();
    if (duration <= 0 || !Number.isFinite(time)) return;
    const targetTime = Math.max(0, Math.min(time, duration));
    this.seekPreviewTime = targetTime;
    this.seekbar.value = (targetTime / duration) * 100;
    this.timeDisplay.textContent = `${this.formatTime(targetTime)} / ${this.formatTime(duration)}`;
  },

  seekTo(time) {
    if (!Number.isFinite(time)) return;
    this.seekPreviewTime = null;
    const duration = this.getDuration();
    const targetTime = Math.max(0, duration > 0 ? Math.min(time, duration) : time);

    if (this.currentQuality === 'audio_only' && this.playbackData?.audio_only_url) {
      const wasPlaying = !this.video.paused;
      this.loadAudioOnlySource(this.playbackData, targetTime, wasPlaying);
      this.onTimeUpdate();
      return;
    }

    this.video.currentTime = targetTime;
  },

  loadAudioOnlySource(data, startTime, autoPlay) {
    const duration = this.getDuration();
    const targetTime = Math.max(0, duration > 0 ? Math.min(startTime, duration) : startTime);
    const source = new URL(data.audio_only_url, window.location.href);
    const startTimeTicks = Math.round(targetTime * 10_000_000);
    const playSessionId = source.searchParams.get('PlaySessionId') || 'mytube_audio';

    this.audioOnlyStartTime = targetTime;
    this.seekPreviewTime = null;
    this.audioOnlyRequestId += 1;
    source.searchParams.set(
      'PlaySessionId',
      `${playSessionId}_seek${startTimeTicks}_${Date.now()}_${this.audioOnlyRequestId}`
    );
    if (startTimeTicks > 0) {
      source.searchParams.set('StartTimeTicks', String(startTimeTicks));
    } else {
      source.searchParams.delete('StartTimeTicks');
    }

    this.video.src = source.toString();
    const onLoaded = () => {
      this.video.removeEventListener('loadedmetadata', onLoaded);
      this.video.playbackRate = this.basePlaybackRate;
      this.onTimeUpdate();
      if (autoPlay) this.video.play().catch(console.warn);
    };
    this.video.addEventListener('loadedmetadata', onLoaded);
    this.video.load();
  },

  loadStreamSource(data, resumeTime = 0, autoPlay = true) {
    this.destroyHls();
    this.seekPreviewTime = null;
    const isApple = this.isIOSOrSafari();
    const supportsAV1 = this.canPlayAV1();

    if (data.current_quality === 'audio_only' && data.audio_only_url) {
      this.loadAudioOnlySource(data, resumeTime, autoPlay);
      return;
    }
    this.audioOnlyStartTime = 0;

    // Case 1: iPhone / iPad / Safari
    if (isApple) {
      // Newer iPhones with hardware AV1 use zero-CPU fMP4 stream copy (hls_url);
      // iPads / older iPhones without AV1 use H.264 transcoded HLS (hls_ios_url)
      const appleStreamUrl = data.use_hls ? data.hls_url : (supportsAV1 ? data.hls_url : data.hls_ios_url);
      this.video.src = appleStreamUrl;
      const onLoaded = () => {
        this.video.removeEventListener('loadedmetadata', onLoaded);
        if (resumeTime > 0) {
          try { this.video.currentTime = resumeTime; } catch (e) {}
        }
        this.video.playbackRate = this.basePlaybackRate;
        if (autoPlay) this.video.play().catch(console.warn);
      };
      this.video.addEventListener('loadedmetadata', onLoaded);
      this.video.load();
      return;
    }

    // Case 2: HLS transcode or audio track or quality preset selected on PC/Android -> Use hls.js with fMP4 HLS stream
    if (data.use_hls && data.hls_url && window.Hls && window.Hls.isSupported()) {
      const hls = new window.Hls({
        enableWorker: true,
        startPosition: resumeTime > 0 ? resumeTime : -1
      });
      this.hlsInstance = hls;
      hls.loadSource(data.hls_url);
      hls.attachMedia(this.video);
      hls.on(window.Hls.Events.MANIFEST_PARSED, () => {
        if (resumeTime > 0) {
          try { this.video.currentTime = resumeTime; } catch (e) {}
        }
        this.video.playbackRate = this.basePlaybackRate;
        if (autoPlay) this.video.play().catch(console.warn);
      });
      hls.on(window.Hls.Events.ERROR, (event, errData) => {
        if (errData.fatal) {
          switch (errData.type) {
            case window.Hls.ErrorTypes.NETWORK_ERROR:
              console.warn('HLS fatal network error, attempting recovery...');
              hls.startLoad();
              break;
            case window.Hls.ErrorTypes.MEDIA_ERROR:
              console.warn('HLS fatal media error, attempting recovery...');
              hls.recoverMediaError();
              break;
            default:
              console.warn('HLS unrecoverable error:', errData);
              this.destroyHls();
              break;
          }
        }
      });
      return;
    }

    // Case 3: Default audio track on PC/Android -> Direct static MKV stream
    this.video.src = data.stream_url;
    const onLoaded = () => {
      this.video.removeEventListener('loadedmetadata', onLoaded);
      if (resumeTime > 0) {
        try { this.video.currentTime = resumeTime; } catch (e) {}
      }
      this.video.playbackRate = this.basePlaybackRate;
      if (autoPlay) this.video.play().catch(console.warn);
    };
    this.video.addEventListener('loadedmetadata', onLoaded);
  },

  startPlayback(playbackData, onWatchedAuto = null) {
    this.stop(true);
    this.isActive = true;
    this.wantPlaying = true;
    this.autoResumedOnHide = false;
    this.onWatchedAutoTriggered = onWatchedAuto;
    this.playbackData = playbackData;
    this.currentVideo = playbackData;
    this.currentQuality = playbackData.current_quality || 'direct';
    this.resetDataUsage();
    this.showOverlay();

    this.buildQualityMenu(playbackData.qualities, this.currentQuality);
    this.buildAudioMenu(playbackData.audio_tracks, playbackData.selected_audio_index);
    this.buildSubMenu(playbackData.subtitles);

    const resumePos = (playbackData.playback_position && playbackData.playback_position > 5 && !playbackData.watched)
      ? playbackData.playback_position
      : 0;

    this.loadStreamSource(playbackData, resumePos, true);
    this.setupMediaSession();
    this.startProgressSync();
    this.updateMiniBar();
  },

  // Shows the video bar on any route except the watch page of the active video
  updateMiniBar() {
    if (!this.miniBar) return;
    const video = this.currentVideo;
    const hash = window.location.hash;
    const onOwnWatch = this.isActive && !!video && hash.startsWith('#watch/')
      && decodeURIComponent(hash.slice('#watch/'.length)) === video.video_id;
    const show = this.isActive && !onOwnWatch;

    this.miniBar.style.display = show ? 'flex' : 'none';
    document.body.classList.toggle('video-mini-active', show);
    if (!show) return;

    this.miniTitle.textContent = video.title || '';
    this.miniChannel.textContent = video.channel_name || '';
    this.miniArt.src = video.thumbnail_url || '';
    this.miniPlayIcon.innerHTML = this.video.paused ? '<path d="M8 5v14l11-7z"/>' : '<path d="M6 19h4V5H6v14zm8-14v14h4V5h-4z"/>';
  },

  onError(e) {
    if (!this.isActive || !this.playbackData) return;
    console.warn('Video element error, checking H.264 HLS fallback:', e);
    if (this.currentQuality === 'audio_only') return;
    const savedTime = this.video.currentTime || 0;
    if (this.isIOSOrSafari() && this.playbackData.hls_ios_url && this.video.src !== this.playbackData.hls_ios_url) {
      this.video.src = this.playbackData.hls_ios_url;
      this.video.load();
      this.video.play().catch(console.warn);
      return;
    }
    if (!this.isIOSOrSafari() && this.playbackData.hls_url && !this.hlsInstance && window.Hls && window.Hls.isSupported()) {
      this.playbackData.use_hls = true;
      this.loadStreamSource(this.playbackData, savedTime, true);
    }
  },

  setupMediaSession() {
    if (!('mediaSession' in navigator) || !this.currentVideo) return;
    try {
      navigator.mediaSession.metadata = new MediaMetadata({
        title: this.currentVideo.title,
        artist: this.currentVideo.channel_name,
        album: 'MyTube',
        artwork: [
          { src: this.currentVideo.thumbnail_url || '/icons/icon-512.png', sizes: '512x512', type: 'image/jpeg' }
        ]
      });

      navigator.mediaSession.setActionHandler('play', () => {
        this.wantPlaying = true;
        this.video.play().catch(console.warn);
      });
      navigator.mediaSession.setActionHandler('pause', () => {
        this.wantPlaying = false;
        this.video.pause();
      });
      navigator.mediaSession.setActionHandler('seekbackward', (details) => {
        this.seekTo(this.getCurrentTime() - (details.seekOffset || this.seekStepSeconds));
        this.updateMediaSessionPosition();
      });
      navigator.mediaSession.setActionHandler('seekforward', (details) => {
        this.seekTo(this.getCurrentTime() + (details.seekOffset || this.seekStepSeconds));
        this.updateMediaSessionPosition();
      });
      navigator.mediaSession.setActionHandler('seekto', (details) => {
        if (details.seekTime !== undefined) {
          this.seekTo(details.seekTime);
          this.updateMediaSessionPosition();
        }
      });
    } catch (e) {
      console.warn('MediaSession setup failed:', e);
    }
  },

  updateMediaSessionPosition() {
    this.notifyNativePlayback(!this.video.paused);
    if (!('mediaSession' in navigator) || typeof navigator.mediaSession.setPositionState !== 'function') return;
    const dur = this.getDuration();
    const cur = this.getCurrentTime();
    if (!dur || !isFinite(dur) || dur <= 0) return;
    try {
      navigator.mediaSession.setPositionState({
        duration: dur,
        playbackRate: this.video.playbackRate || 1.0,
        position: Math.max(0, Math.min(cur, dur))
      });
    } catch (e) {}
  },

  // Android wrapper app (MyTube/android): drives the background-playback service and lock-screen controls.
  notifyNativePlayback(isPlaying) {
    const bridge = window.MyTubeAndroid;
    if (!bridge || !this.isActive || !this.currentVideo) return;
    const num = (v) => (Number.isFinite(v) && v > 0 ? v : 0);
    try {
      const thumb = this.currentVideo.thumbnail_url;
      bridge.onPlaybackState(
        !!isPlaying,
        this.currentVideo.title || '',
        this.currentVideo.channel_name || '',
        thumb ? new URL(thumb, window.location.href).href : '',
        num(this.getCurrentTime()),
        num(this.getDuration()),
        num(this.video.playbackRate) || 1
      );
    } catch (e) {}
  },

  nativeCommand(command, arg) {
    if (!this.isActive) return;
    switch (command) {
      case 'play':
        this.wantPlaying = true;
        this.video.play().catch(console.warn);
        break;
      case 'pause':
        this.wantPlaying = false;
        this.video.pause();
        break;
      case 'seekbackward':
        this.seekTo(this.getCurrentTime() - this.seekStepSeconds);
        this.updateMediaSessionPosition();
        break;
      case 'seekforward':
        this.seekTo(this.getCurrentTime() + this.seekStepSeconds);
        this.updateMediaSessionPosition();
        break;
      case 'seekto':
        if (Number.isFinite(arg)) {
          this.seekTo(arg);
          this.updateMediaSessionPosition();
        }
        break;
    }
  },

  // Subtitles and audio are offered only in English and Vietnamese. Codes such as "vi-orig" or "en-US" map to their base.
  languageNames: { en: 'English', vi: 'Vietnamese' },

  englishVietnameseCode(language) {
    const code = (language || '').toLowerCase().split('-')[0];
    return code === 'en' || code === 'vi' ? code : null;
  },

  audioLanguageChoices(tracks) {
    const best = {};
    tracks.forEach((track) => {
      const code = this.englishVietnameseCode(track.language);
      if (!code) return;
      const isHigh = /high/i.test(track.title || '');
      if (!best[code] || (isHigh && !/high/i.test(best[code].title || ''))) best[code] = track;
    });
    return Object.keys(this.languageNames).filter((code) => best[code]).map((code) => best[code]);
  },

  subtitleChoices(subtitles) {
    // Manually written tracks beat automatic ones, and the original-language variant is used only as a fallback.
    const rank = (sub) => (/\(auto\)/.test(sub.title || '') ? 2 : 0) + (/orig/i.test(sub.language || '') ? 1 : 0);
    const best = {};
    (subtitles || []).forEach((sub) => {
      const code = this.englishVietnameseCode(sub.language);
      if (!code) return;
      if (!best[code] || rank(sub) < rank(best[code])) best[code] = sub;
    });
    return Object.keys(this.languageNames).filter((code) => best[code]).map((code) => best[code]);
  },

  // Phones (shorter viewport side <= 600px) start at 480p to save data; everything else starts at 1080p
  defaultQuality() {
    return Math.min(window.innerWidth, window.innerHeight) <= 600 ? '480p' : '1080p';
  },

  buildQualityMenu(qualities, currentQuality) {
    if (!this.qualityMenu) return;
    this.qualityMenu.innerHTML = '';
    this.currentQuality = currentQuality || 'direct';
    if (!qualities || qualities.length === 0) {
      if (this.qualityBtn) this.qualityBtn.style.display = 'none';
      return;
    }
    if (this.qualityBtn) this.qualityBtn.style.display = 'flex';

    qualities.forEach((q) => {
      const item = document.createElement('div');
      item.className = `menu-item ${q.id === this.currentQuality ? 'selected' : ''}`;
      item.textContent = q.label;
      item.addEventListener('click', (e) => {
        e.stopPropagation();
        this.switchQuality(q.id);
        this.closeAllDropdowns();
      });
      this.qualityMenu.appendChild(item);
    });
  },

  async switchQuality(qualityKey) {
    if (qualityKey === this.currentQuality) return;
    this.currentQuality = qualityKey;
    const currentPos = this.getCurrentTime();
    const wasPlaying = !this.video.paused;

    if (window.App) window.App.showToast(`Switching quality to ${qualityKey.toUpperCase()}...`);
    const data = await api.getPlayback(this.currentVideo.video_id, this.selectedAudioIndex, qualityKey);
    if (data) {
      this.playbackData = data;
      this.currentQuality = data.current_quality || qualityKey;
      this.lastUsageMediaTime = null;
      this.loadStreamSource(data, currentPos, wasPlaying);

      if (this.qualityMenu) {
        this.qualityMenu.querySelectorAll('.menu-item').forEach((item, idx) => {
          const q = data.qualities ? data.qualities[idx] : null;
          item.classList.toggle('selected', q && q.id === this.currentQuality);
        });
      }
    }
  },

  buildAudioMenu(audioTracks, selectedIndex) {
    this.audioMenu.innerHTML = '';
    if (!audioTracks || audioTracks.length === 0) {
      this.audioBtn.style.display = 'none';
      return;
    }
    this.selectedAudioIndex = selectedIndex ?? audioTracks[0].index;

    // The default (high quality) track plays unless English and Vietnamese are both available to switch between.
    const choices = this.audioLanguageChoices(audioTracks);
    if (choices.length < 2) {
      this.audioBtn.style.display = 'none';
      return;
    }
    this.audioBtn.style.display = 'flex';
    const current = audioTracks.find((t) => String(t.index) === String(this.selectedAudioIndex));
    const currentCode = this.englishVietnameseCode(current?.language);

    choices.forEach((track) => {
      const code = this.englishVietnameseCode(track.language);
      const item = document.createElement('div');
      item.className = `menu-item ${code === currentCode ? 'selected' : ''}`;
      item.dataset.code = code;
      item.textContent = this.languageNames[code];
      item.addEventListener('click', (e) => {
        e.stopPropagation();
        this.switchAudioTrack(track.index);
        this.closeAllDropdowns();
      });
      this.audioMenu.appendChild(item);
    });
  },

  async switchAudioTrack(trackIndex) {
    if (trackIndex === this.selectedAudioIndex) return;
    this.selectedAudioIndex = trackIndex;
    const currentPos = this.getCurrentTime();
    const wasPlaying = !this.video.paused;

    if (window.App) window.App.showToast('Switching audio track...');
    const data = await api.getPlayback(this.currentVideo.video_id, trackIndex, this.currentQuality);
    if (data) {
      this.playbackData = data;
      this.loadStreamSource(data, currentPos, wasPlaying);

      const selected = data.audio_tracks.find((t) => String(t.index) === String(trackIndex));
      const code = this.englishVietnameseCode(selected?.language);
      this.audioMenu.querySelectorAll('.menu-item').forEach((item) => {
        item.classList.toggle('selected', item.dataset.code === code);
      });
    }
  },

  buildSubMenu(subtitles) {
    this.subMenu.innerHTML = '';
    this.clearSubtitles();
    this.subtitleOffset = 0;

    const choices = this.subtitleChoices(subtitles);
    const hasSubtitles = choices.length > 0;
    this.subBtn.style.display = hasSubtitles ? 'flex' : 'none';

    // Shift / Timing controls section
    const shiftContainer = document.createElement('div');
    shiftContainer.className = 'sub-shift-container';
    shiftContainer.innerHTML = `
      <div class="sub-shift-header">
        <span class="sub-shift-title">Subtitle Timing</span>
        <span class="sub-shift-value">0.0s</span>
      </div>
      <div class="sub-shift-actions">
        <button type="button" class="sub-shift-btn" data-offset-delta="-5" title="Shift subtitles earlier (-5s)">-5s</button>
        <button type="button" class="sub-shift-btn" data-offset-delta="-0.5" title="Shift subtitles earlier (-0.5s)">-0.5s</button>
        <button type="button" class="sub-shift-btn sub-shift-reset disabled" id="sub-shift-reset" title="Reset shift to 0.0s" disabled>Reset</button>
        <button type="button" class="sub-shift-btn" data-offset-delta="0.5" title="Shift subtitles later (+0.5s)">+0.5s</button>
        <button type="button" class="sub-shift-btn" data-offset-delta="5" title="Shift subtitles later (+5s)">+5s</button>
      </div>
    `;

    shiftContainer.addEventListener('click', (e) => e.stopPropagation());

    shiftContainer.querySelectorAll('[data-offset-delta]').forEach((btn) => {
      btn.addEventListener('click', (e) => {
        e.stopPropagation();
        this.adjustSubtitleOffset(parseFloat(btn.dataset.offsetDelta));
      });
    });
    shiftContainer.querySelector('#sub-shift-reset').addEventListener('click', (e) => {
      e.stopPropagation();
      this.setSubtitleOffset(0);
    });

    this.subMenu.appendChild(shiftContainer);

    const sizeContainer = document.createElement('div');
    sizeContainer.className = 'sub-shift-container sub-size-container';
    sizeContainer.innerHTML = `
      <div class="sub-shift-header">
        <span class="sub-shift-title">Subtitle Size</span>
        <span class="sub-size-value"></span>
      </div>
      <div class="sub-shift-actions">
        <button type="button" class="sub-shift-btn" id="sub-size-minus" title="Decrease subtitle size">A-</button>
        <button type="button" class="sub-shift-btn" id="sub-size-plus" title="Increase subtitle size">A+</button>
      </div>
    `;

    sizeContainer.addEventListener('click', (e) => e.stopPropagation());
    sizeContainer.querySelector('#sub-size-minus').addEventListener('click', (e) => {
      e.stopPropagation();
      this.adjustSubtitleFontScale(-0.1);
    });
    sizeContainer.querySelector('#sub-size-plus').addEventListener('click', (e) => {
      e.stopPropagation();
      this.adjustSubtitleFontScale(0.1);
    });

    this.subMenu.appendChild(sizeContainer);
    this.applySubtitleFontScale();

    const divider = document.createElement('div');
    divider.className = 'dropdown-divider';
    this.subMenu.appendChild(divider);

    const tracksContainer = document.createElement('div');
    tracksContainer.className = 'sub-tracks-list';

    const offItem = document.createElement('div');
    offItem.className = 'menu-item selected';
    offItem.dataset.subIndex = '-1';
    offItem.textContent = 'Subtitles: Off';
    offItem.addEventListener('click', (e) => {
      e.stopPropagation();
      this.switchSubtitle(-1);
    });
    tracksContainer.appendChild(offItem);

    if (hasSubtitles) {
      choices.forEach((sub) => {
        const item = document.createElement('div');
        item.className = 'menu-item';
        item.dataset.subIndex = String(sub.index);
        item.textContent = this.languageNames[this.englishVietnameseCode(sub.language)];
        item.addEventListener('click', (e) => {
          e.stopPropagation();
          this.switchSubtitle(sub.index, sub.url, sub.language, sub.title);
        });
        tracksContainer.appendChild(item);
      });
    }

    this.subMenu.appendChild(tracksContainer);
  },

  removeNativeTracks() {
    this.video.querySelectorAll('track').forEach((t) => t.remove());
  },

  attachNativeTrack(meta) {
    this.removeNativeTracks();
    const track = document.createElement('track');
    track.kind = 'subtitles';
    track.label = meta.label;
    track.srclang = meta.lang;
    track.src = meta.url;
    track.default = true;
    this.video.appendChild(track);
  },

  clearSubtitles() {
    this.selectedSubIndex = -1;
    this.currentSubMeta = null;
    this.subtitleCues = [];
    if (this.subtitleOverlay) {
      this.subtitleOverlay.style.display = 'none';
      this.subtitleOverlay.innerHTML = '';
    }
    this.removeNativeTracks();
    this.notifySubtitleChanged();
  },

  // The watch page listens for this to show or hide its AI synthesis button
  notifySubtitleChanged() {
    window.dispatchEvent(new CustomEvent('mytube:subtitle-changed', {
      detail: this.currentSubMeta && this.currentVideo
        ? { videoId: this.currentVideo.video_id, index: this.currentSubMeta.index, label: this.currentSubMeta.label }
        : null,
    }));
  },

  async switchSubtitle(index, url = null, lang = 'en', label = 'Subtitle') {
    this.clearSubtitles();
    this.selectedSubIndex = index;

    this.subMenu.querySelectorAll('.menu-item[data-sub-index]').forEach((item) => {
      const subIdx = parseInt(item.dataset.subIndex, 10);
      item.classList.toggle('selected', subIdx === Number(index));
    });

    if (index < 0 || !url) return;

    this.currentSubMeta = { index, url, lang, label };
    this.notifySubtitleChanged();

    try {
      const res = await fetch(url);
      if (res.ok) {
        const vttText = await res.text();
        this.subtitleCues = this.parseWebVTT(vttText);
        this.renderActiveSubtitleCue();
      }
    } catch (e) {
      console.warn('Failed to fetch subtitle VTT:', e);
    }
  },

  parseWebVTT(vttText) {
    const cues = [];
    const blocks = vttText.replace(/\r\n/g, '\n').split('\n\n');
    for (const block of blocks) {
      const lines = block.trim().split('\n');
      let timeLineIdx = -1;
      for (let i = 0; i < lines.length; i++) {
        if (lines[i].includes('-->')) {
          timeLineIdx = i;
          break;
        }
      }
      if (timeLineIdx === -1) continue;

      const timeParts = lines[timeLineIdx].split('-->');
      const start = this.parseVttTimestamp(timeParts[0].trim());
      const end = this.parseVttTimestamp(timeParts[1].trim().split(/\s+/)[0]);
      if (isNaN(start) || isNaN(end) || end <= start) continue;

      const rawText = lines
        .slice(timeLineIdx + 1)
        .join('\n')
        .replace(/<[^>]+>/g, '')
        .replace(/&nbsp;/g, ' ')
        .trim();

      if (!rawText) continue;
      if (end - start < 0.05) continue;

      cues.push({ start, end, text: rawText });
    }
    return cues;
  },

  parseVttTimestamp(ts) {
    const parts = ts.split(':');
    if (parts.length === 3) {
      return parseFloat(parts[0]) * 3600 + parseFloat(parts[1]) * 60 + parseFloat(parts[2].replace(',', '.'));
    } else if (parts.length === 2) {
      return parseFloat(parts[0]) * 60 + parseFloat(parts[1].replace(',', '.'));
    }
    return NaN;
  },

  adjustSubtitleOffset(delta) {
    this.subtitleOffset = Math.round(((this.subtitleOffset || 0) + delta) * 10) / 10;
    this.updateSubtitleOffsetDisplay();
    this.renderActiveSubtitleCue();
  },

  setSubtitleOffset(val = 0) {
    this.subtitleOffset = Math.round(val * 10) / 10;
    this.updateSubtitleOffsetDisplay();
    this.renderActiveSubtitleCue();
  },

  formatSubtitleOffset(offset) {
    const val = offset || 0;
    if (val > 0) return `+${val.toFixed(1)}s`;
    if (val < 0) return `${val.toFixed(1)}s`;
    return '0.0s';
  },

  updateSubtitleOffsetDisplay() {
    if (!this.subMenu) return;
    const valEl = this.subMenu.querySelector('.sub-shift-value');
    if (valEl) {
      valEl.textContent = this.formatSubtitleOffset(this.subtitleOffset);
    }
    const resetBtn = this.subMenu.querySelector('.sub-shift-reset');
    if (resetBtn) {
      const isZero = (this.subtitleOffset || 0) === 0;
      resetBtn.disabled = isZero;
      resetBtn.classList.toggle('disabled', isZero);
    }
  },

  adjustSubtitleFontScale(delta) {
    const next = Math.round(((this.subtitleFontScale || 1) + delta) * 10) / 10;
    this.subtitleFontScale = Math.min(2.4, Math.max(0.6, next));
    this.applySubtitleFontScale();
  },

  applySubtitleFontScale() {
    if (this.subtitleOverlay) {
      this.subtitleOverlay.style.setProperty('--subtitle-font-scale', String(this.subtitleFontScale));
    }
    if (this.subMenu) {
      const valEl = this.subMenu.querySelector('.sub-size-value');
      if (valEl) valEl.textContent = `${Math.round(this.subtitleFontScale * 100)}%`;
    }
  },

  renderActiveSubtitleCue() {
    if (!this.subtitleOverlay || this.selectedSubIndex < 0 || this.subtitleCues.length === 0) {
      if (this.subtitleOverlay) this.subtitleOverlay.style.display = 'none';
      return;
    }

    const now = this.getCurrentTime();
    const adjustedTime = now - (this.subtitleOffset || 0);
    let activeText = '';
    for (let i = 0; i < this.subtitleCues.length; i++) {
      const c = this.subtitleCues[i];
      if (adjustedTime >= c.start && adjustedTime <= c.end) {
        activeText = c.text;
      } else if (c.start > adjustedTime) {
        break;
      }
    }

    if (activeText) {
      this.subtitleOverlay.style.display = 'block';
      this.subtitleOverlay.innerHTML = `<span>${this.escapeHtml(activeText)}</span>`;
    } else {
      this.subtitleOverlay.style.display = 'none';
    }
  },

  escapeHtml(str) {
    return str
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;');
  },

  setSpeed(rate) {
    this.basePlaybackRate = rate;
    this.video.playbackRate = rate;
    this.speedMenu.querySelectorAll('.menu-item').forEach((item) => {
      item.classList.toggle('selected', parseFloat(item.dataset.speed) === rate);
    });
  },

  // Level -3..+3: negative values reduce brightness (gain), positive values lift dark detail (gamma).
  setShadowBoost(level, persist = true) {
    const key = String(level);
    const resolved = Object.prototype.hasOwnProperty.call(this.shadowBoostLevels, key) ? key : '0';
    const { exponent, gain } = this.shadowBoostLevels[resolved];
    const isNeutral = resolved === '0';
    this.shadowBoostLevel = resolved;
    const filter = document.getElementById('shadow-boost-filter');
    if (filter) {
      filter.querySelectorAll('feFuncR, feFuncG, feFuncB').forEach((fn) => {
        fn.setAttribute('exponent', String(exponent));
        fn.setAttribute('amplitude', String(gain));
      });
    }
    // iOS Safari ignores CSS/SVG filters on <video>, so the adjustment is drawn through a WebGL canvas there
    const useCanvas = !isNeutral && this.isIOSDevice();
    if (this.video) {
      this.video.style.filter = (isNeutral || useCanvas) ? '' : 'url(#shadow-boost-filter)';
    }
    if (useCanvas) {
      this.startShadowCanvas(exponent, gain);
    } else {
      this.stopShadowCanvas();
    }
    if (this.shadowBtn) this.shadowBtn.classList.toggle('active', !isNeutral);
    if (this.shadowMenu) {
      this.shadowMenu.querySelectorAll('.menu-item').forEach((item) => {
        item.classList.toggle('selected', item.dataset.level === resolved);
      });
    }
    if (persist) {
      try { localStorage.setItem(this.shadowBoostStorageKey, resolved); } catch (e) {}
    }
  },


  createShadowGl() {
    const canvas = document.createElement('canvas');
    canvas.className = 'video-shadow-canvas';
    canvas.setAttribute('aria-hidden', 'true');
    const gl = canvas.getContext('webgl', { premultipliedAlpha: false });
    if (!gl) return false;

    // Same math as the SVG path: gamma per channel (pow), then saturate 1.15 (the filter uses sRGB space)
    const vertexSource = `
      attribute vec2 a_pos;
      varying vec2 v_uv;
      void main() {
        v_uv = a_pos * 0.5 + 0.5;
        gl_Position = vec4(a_pos, 0.0, 1.0);
      }`;
    const fragmentSource = `
      precision highp float;
      uniform sampler2D u_frame;
      uniform float u_exponent;
      uniform float u_gain;
      uniform float u_saturation;
      varying vec2 v_uv;
      void main() {
        vec3 c = pow(texture2D(u_frame, v_uv).rgb, vec3(u_exponent)) * u_gain;
        float luma = dot(c, vec3(0.2126, 0.7152, 0.0722));
        gl_FragColor = vec4(clamp(mix(vec3(luma), c, u_saturation), 0.0, 1.0), 1.0);
      }`;
    const compile = (type, source) => {
      const shader = gl.createShader(type);
      gl.shaderSource(shader, source);
      gl.compileShader(shader);
      return shader;
    };
    const program = gl.createProgram();
    gl.attachShader(program, compile(gl.VERTEX_SHADER, vertexSource));
    gl.attachShader(program, compile(gl.FRAGMENT_SHADER, fragmentSource));
    gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
      console.warn('Shadow boost shader failed:', gl.getProgramInfoLog(program));
      return false;
    }
    gl.useProgram(program);

    gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), gl.STATIC_DRAW);
    const posLoc = gl.getAttribLocation(program, 'a_pos');
    gl.enableVertexAttribArray(posLoc);
    gl.vertexAttribPointer(posLoc, 2, gl.FLOAT, false, 0, 0);
    gl.uniform1f(gl.getUniformLocation(program, 'u_saturation'), 1.15);

    const texture = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, texture);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, true);

    this.video.insertAdjacentElement('afterend', canvas);
    this.shadowGl = {
      canvas,
      gl,
      texture,
      exponentLoc: gl.getUniformLocation(program, 'u_exponent'),
      gainLoc: gl.getUniformLocation(program, 'u_gain'),
      exponent: 1,
      gain: 1,
      active: false,
      rafId: 0,
    };

    ['play', 'playing', 'pause', 'seeked', 'loadeddata', 'ended'].forEach((name) => {
      this.video.addEventListener(name, () => {
        const s = this.shadowGl;
        if (s && s.active && !s.rafId) this.shadowTick();
      });
    });
    return true;
  },

  startShadowCanvas(exponent, gain) {
    if (!this.shadowGl && !this.createShadowGl()) return;
    const s = this.shadowGl;
    s.exponent = exponent;
    s.gain = gain;
    s.active = true;
    s.canvas.classList.add('active');
    if (!s.rafId) this.shadowTick();
  },

  stopShadowCanvas() {
    const s = this.shadowGl;
    if (!s) return;
    s.active = false;
    if (s.rafId) cancelAnimationFrame(s.rafId);
    s.rafId = 0;
    s.canvas.classList.remove('active');
  },

  // Draws the current frame, then keeps drawing on each animation frame while the video plays
  shadowTick() {
    const s = this.shadowGl;
    if (!s || !s.active) return;
    const v = this.video;
    if (v.readyState >= 2 && v.videoWidth) {
      if (s.canvas.width !== v.videoWidth || s.canvas.height !== v.videoHeight) {
        s.canvas.width = v.videoWidth;
        s.canvas.height = v.videoHeight;
        s.gl.viewport(0, 0, v.videoWidth, v.videoHeight);
      }
      try {
        s.gl.bindTexture(s.gl.TEXTURE_2D, s.texture);
        s.gl.texImage2D(s.gl.TEXTURE_2D, 0, s.gl.RGBA, s.gl.RGBA, s.gl.UNSIGNED_BYTE, v);
        s.gl.uniform1f(s.exponentLoc, s.exponent);
        s.gl.uniform1f(s.gainLoc, s.gain);
        s.gl.drawArrays(s.gl.TRIANGLE_STRIP, 0, 4);
      } catch (err) {
        // e.g. DRM or cross-origin video that WebGL cannot read; play without the boost
        console.warn('Shadow boost unavailable for this video:', err);
        this.stopShadowCanvas();
        return;
      }
    }
    if (!s.active) return;
    s.rafId = (!v.paused && !v.ended) ? requestAnimationFrame(() => this.shadowTick()) : 0;
  },

  isFullscreen() {
    return Boolean(document.fullscreenElement || document.webkitFullscreenElement || this.isPseudoFs);
  },

  isPseudoLandscape() {
    return Boolean(this.isPseudoFs && this.container && this.container.classList.contains('pseudo-landscape'));
  },

  isVideoLandscape() {
    const vw = this.video?.videoWidth || 16;
    const vh = this.video?.videoHeight || 9;
    return vw >= vh;
  },

  updatePseudoOrientation() {
    if (!this.container) return;
    if (!this.isPseudoFs) {
      this.container.classList.remove('pseudo-landscape');
      return;
    }
    const isViewportPortrait = window.innerHeight > window.innerWidth;
    if (isViewportPortrait && this.isVideoLandscape()) {
      this.container.classList.add('pseudo-landscape');
    } else {
      this.container.classList.remove('pseudo-landscape');
    }
  },

  updateFullscreenIcon() {
    if (!this.fullscreenIcon) return;
    const expandSvg = '<path d="M7 14H5v5h5v-2H7v-3zm-2-4h2V7h3V5H5v5zm12 7h-3v2h5v-5h-2v3zM14 5v2h3v3h2V5h-5z"/>';
    const compressSvg = '<path d="M5 16h3v3h2v-5H5v2zm3-8H5v2h5V5H8v3zm6 11h2v-3h3v-2h-5v5zm2-11V5h-2v5h5V8h-3z"/>';
    this.fullscreenIcon.innerHTML = this.isFullscreen() ? compressSvg : expandSvg;
  },

  enterPseudoFullscreen() {
    this.isPseudoFs = true;
    this.container.classList.add('pseudo-fullscreen');
    document.body.classList.add('player-pseudo-fs');
    this.updatePseudoOrientation();
    this.updateFullscreenIcon();
    this.showOverlay();
  },

  exitPseudoFullscreen() {
    this.isPseudoFs = false;
    if (this.container) {
      this.container.classList.remove('pseudo-fullscreen', 'pseudo-landscape');
    }
    document.body.classList.remove('player-pseudo-fs');
    this.updateFullscreenIcon();
  },

  exitFullscreen() {
    if (this.isPseudoFs) {
      this.exitPseudoFullscreen();
      return;
    }
    if (screen.orientation && typeof screen.orientation.unlock === 'function') {
      try { screen.orientation.unlock(); } catch (e) {}
    }
    if (document.exitFullscreen && document.fullscreenElement) {
      document.exitFullscreen().catch(console.warn);
    } else if (document.webkitExitFullscreen && document.webkitFullscreenElement) {
      document.webkitExitFullscreen();
    }
  },

  toggleFullscreen() {
    if (this.isFullscreen()) {
      this.exitFullscreen();
      return;
    }

    // Use standard Element Fullscreen on PC, Android, and iPad;
    // on iPhone (where <div> requestFullscreen is unsupported), use custom pseudo-fullscreen
    // instead of video.webkitEnterFullscreen() so all custom controls & gestures work!
    const reqFs = this.container.requestFullscreen || this.container.webkitRequestFullscreen;
    if (reqFs) {
      try {
        const res = reqFs.call(this.container);
        if (res && typeof res.then === 'function') {
          res.then(() => {
            if (this.isVideoLandscape() && screen.orientation && typeof screen.orientation.lock === 'function') {
              screen.orientation.lock('landscape').catch(() => {});
            }
            this.updateFullscreenIcon();
          }).catch(() => {
            this.enterPseudoFullscreen();
          });
        } else {
          this.updateFullscreenIcon();
        }
      } catch (e) {
        this.enterPseudoFullscreen();
      }
    } else {
      this.enterPseudoFullscreen();
    }
  },

  hasOpenDropdown() {
    return (
      (this.qualityMenu && this.qualityMenu.classList.contains('active')) ||
      this.audioMenu.classList.contains('active') ||
      this.subMenu.classList.contains('active') ||
      this.speedMenu.classList.contains('active') ||
      (this.shadowMenu && this.shadowMenu.classList.contains('active'))
    );
  },

  toggleDropdown(menu, anchor) {
    if (!menu) return;
    const isShowing = menu.classList.contains('active');
    this.closeAllDropdowns();
    if (!isShowing) {
      // Native fullscreen only shows the fullscreen element's subtree; pseudo-fullscreen
      // uses a CSS transform on the container, which would offset fixed-position menus.
      const nativeFullscreen = document.fullscreenElement === this.container;
      (nativeFullscreen ? this.container : document.body).appendChild(menu);
      menu.classList.add('active');
      this.container.classList.add('dropdown-open');
      if (this.overlayHideTimeout) clearTimeout(this.overlayHideTimeout);
      if (!anchor) return;

      const rect = anchor.getBoundingClientRect();
      const narrowScreen = window.matchMedia('(max-width: 1080px)').matches;
      const viewportHeight = window.innerHeight;
      const playerRect = this.container.getBoundingClientRect();
      const belowPlayerTop = playerRect.bottom + 8;
      const belowPlayerSpace = viewportHeight - belowPlayerTop - 8;
      const placeBelowPlayer = narrowScreen && belowPlayerSpace >= 160;
      const spaceAbove = rect.top - 16;
      const spaceBelow = viewportHeight - rect.bottom - 16;
      const placeAbove = !placeBelowPlayer && spaceAbove >= spaceBelow;
      let available = spaceBelow;
      if (placeBelowPlayer) available = belowPlayerSpace;
      else if (placeAbove) available = spaceAbove;
      const maxHeight = Math.min(320, Math.max(100, available));
      menu.style.maxHeight = `${maxHeight}px`;
      const height = Math.min(menu.scrollHeight, maxHeight);
      const width = menu.offsetWidth;
      let top = rect.bottom + 8;
      if (placeBelowPlayer) top = belowPlayerTop;
      else if (placeAbove) top = rect.top - height - 8;
      const left = Math.max(8, Math.min(window.innerWidth - width - 8, rect.right - width));
      menu.style.left = `${left}px`;
      menu.style.top = `${top}px`;
    }
  },

  closeAllDropdowns() {
    if (this.qualityMenu) this.qualityMenu.classList.remove('active');
    this.audioMenu.classList.remove('active');
    this.subMenu.classList.remove('active');
    this.speedMenu.classList.remove('active');
    if (this.shadowMenu) this.shadowMenu.classList.remove('active');
    if (this.container) this.container.classList.remove('dropdown-open');
  },

  showOverlay() {
    this.overlay.classList.add('show');
    this.container.classList.remove('hide-cursor');
    if (this.overlayHideTimeout) clearTimeout(this.overlayHideTimeout);
    if (!this.video.paused && !this.isHoveringControls && !this.hasOpenDropdown()) {
      this.overlayHideTimeout = setTimeout(() => {
        if (!this.video.paused && !this.isHoveringControls && !this.hasOpenDropdown()) {
          this.hideOverlay();
        }
      }, 3000);
    }
  },

  hideOverlay() {
    this.closeAllDropdowns();
    this.overlay.classList.remove('show');
    if (!this.video.paused) {
      this.container.classList.add('hide-cursor');
    }
  },

  updatePlayState(isPlaying) {
    const playSvg = '<path d="M8 5v14l11-7z"/>';
    const pauseSvg = '<path d="M6 19h4V5H6v14zm8-14v14h4V5h-4z"/>';
    this.playIcon.innerHTML = isPlaying ? pauseSvg : playSvg;
    this.updateMiniBar();

    if ('mediaSession' in navigator) {
      try {
        navigator.mediaSession.playbackState = isPlaying ? 'playing' : 'paused';
      } catch (e) {}
    }
    this.notifyNativePlayback(isPlaying);

    if (isPlaying) {
      this.showOverlay();
    } else {
      this.overlay.classList.add('show');
      this.container.classList.remove('hide-cursor');
      if (this.overlayHideTimeout) clearTimeout(this.overlayHideTimeout);
    }
  },

  onTimeUpdate() {
    const cur = Number.isFinite(this.seekPreviewTime) ? this.seekPreviewTime : this.getCurrentTime();
    const dur = this.getDuration();
    if (dur > 0) {
      this.seekbar.value = (Math.min(cur, dur) / dur) * 100;
    }
    this.timeDisplay.textContent = `${this.formatTime(cur)} / ${this.formatTime(dur)}`;
    if (this.miniBar && this.miniBar.style.display !== 'none' && dur > 0) {
      this.miniProgressFill.style.width = `${(Math.min(cur, dur) / dur) * 100}%`;
    }
    this.renderActiveSubtitleCue();
    this.updateDataUsage();
  },

  getCurrentMbPerHour() {
    const active = this.playbackData && this.playbackData.qualities
      ? this.playbackData.qualities.find((q) => q.is_active)
      : null;
    return active && active.mb_per_hour ? active.mb_per_hour : null;
  },

  resetDataUsage() {
    this.consumedBytes = 0;
    this.lastUsageMediaTime = null;
    this.renderDataUsage();
  },

  // Estimates data from played media time at the active quality's bitrate; seeks are skipped
  updateDataUsage() {
    const now = this.getCurrentTime();
    const last = this.lastUsageMediaTime;
    this.lastUsageMediaTime = now;
    if (last === null || this.video.paused) return;
    const delta = now - last;
    const mbPerHour = this.getCurrentMbPerHour();
    if (delta > 0 && delta <= 2 && mbPerHour) {
      this.consumedBytes += delta * (mbPerHour * 1000000 / 3600);
    }
    this.renderDataUsage();
  },

  renderDataUsage() {
    if (!this.dataUsageEl) return;
    if (!this.getCurrentMbPerHour()) {
      this.dataUsageEl.textContent = 'Data used: not available for this quality';
      return;
    }
    const mb = this.consumedBytes / 1000000;
    const text = mb >= 1000 ? `${(mb / 1000).toFixed(2)} GB` : `${mb.toFixed(1)} MB`;
    this.dataUsageEl.textContent = `Data used: ${text}`;
  },

  onLoadedMetadata() {
    this.onTimeUpdate();
    this.updatePseudoOrientation();
    this.updateMediaSessionPosition();
  },

  async onEnded() {
    this.wantPlaying = false;
    if (this.currentVideo) {
      const dur = this.getDuration();
      const res = await api.reportProgress(this.currentVideo.video_id, dur, dur, true);
      if (res && res.watched && this.onWatchedAutoTriggered) {
        this.onWatchedAutoTriggered();
      }
    }
  },

  startProgressSync() {
    this.stopProgressSync();
    this.lastJellyfinProgressSync = 0;
    this.progressSyncInterval = setInterval(async () => {
      if (this.progressSyncInFlight) return;
      const dur = this.getDuration();
      if (this.currentVideo && !this.video.paused && dur > 0) {
        this.progressSyncInFlight = true;
        const syncToJellyfin = Date.now() - this.lastJellyfinProgressSync >= 30000;
        try {
          this.updateMediaSessionPosition();
          const res = await api.reportProgress(
            this.currentVideo.video_id,
            this.getCurrentTime(),
            dur,
            syncToJellyfin
          );
          if (syncToJellyfin && res) this.lastJellyfinProgressSync = Date.now();
          if (res && res.watched && !this.currentVideo.watched) {
            this.currentVideo.watched = true;
            if (this.onWatchedAutoTriggered) {
              this.onWatchedAutoTriggered();
            }
          }
        } finally {
          this.progressSyncInFlight = false;
        }
      }
    }, 5000);
  },

  stopProgressSync() {
    if (this.progressSyncInterval) {
      clearInterval(this.progressSyncInterval);
      this.progressSyncInterval = null;
    }
  },

  formatTime(seconds) {
    if (!Number.isFinite(seconds) || seconds < 0) return '0:00';
    const mins = Math.floor(seconds / 60);
    const secs = Math.floor(seconds % 60);
    const hours = Math.floor(mins / 60);
    if (hours > 0) {
      const remMins = mins % 60;
      return `${hours}:${remMins < 10 ? '0' : ''}${remMins}:${secs < 10 ? '0' : ''}${secs}`;
    }
    return `${mins}:${secs < 10 ? '0' : ''}${secs}`;
  },

  stop(keepFullscreen = false) {
    this.stopProgressSync();
    this.wantPlaying = false;
    this.autoResumedOnHide = false;
    if (!keepFullscreen && this.isPseudoFs) {
      this.exitPseudoFullscreen();
    }
    if (this.singleTapTimer) {
      clearTimeout(this.singleTapTimer);
      this.singleTapTimer = null;
    }
    if (this.doubleTapIndicatorTimer) {
      clearTimeout(this.doubleTapIndicatorTimer);
      this.doubleTapIndicatorTimer = null;
    }
    if (this.doubleTapLeft) {
      this.doubleTapLeft.classList.remove('active');
      this.doubleTapLeft.style.display = 'none';
    }
    if (this.doubleTapRight) {
      this.doubleTapRight.classList.remove('active');
      this.doubleTapRight.style.display = 'none';
    }
    this.consecutiveTapCount = 0;

    const dur = this.getDuration();
    const currentTime = this.getCurrentTime();
    if (this.isActive && this.currentVideo && dur > 0 && currentTime > 0) {
      api.reportProgress(
        this.currentVideo.video_id,
        currentTime,
        dur,
        true
      );
    }
    if (this.isActive) {
      fetch('/api/videos/stop-encodings', { method: 'POST', keepalive: true }).catch(() => {});
    }
    this.isActive = false;
    if (window.MyTubeAndroid) {
      try { window.MyTubeAndroid.onPlaybackStopped(); } catch (e) {}
    }
    this.destroyHls();
    this.clearSubtitles();
    this.subtitleOffset = 0;
    this.video.pause();
    this.video.removeAttribute('src');
    this.video.load();
    this.closeAllDropdowns();
    this.updateMiniBar();
  }
};

window.Player = Player;
