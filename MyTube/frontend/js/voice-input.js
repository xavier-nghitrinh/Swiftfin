/**
 * Microphone input for the search bar and AI chat.
 * Records with MediaRecorder, converts the take to 16 kHz mono WAV and sends it to /api/transcribe.
 * The transcript is appended to the target input for review; nothing is submitted.
 */
const VoiceInput = {
  MAX_RECORDING_MS: 60000,
  SAMPLE_RATE: 16000,
  session: null,

  isSupported() {
    return Boolean(window.isSecureContext && navigator.mediaDevices?.getUserMedia && window.MediaRecorder);
  },

  bind(button) {
    if (!this.isSupported()) {
      button.disabled = true;
      button.title = 'Voice input needs HTTPS or localhost';
      return;
    }
    const input = document.getElementById(button.dataset.voiceTarget);
    button.addEventListener('click', () => this.toggle(button, input));
  },

  async toggle(button, input) {
    if (this.session) {
      if (this.session.button === button) this.stop();
      else App.showToast('Finish the current voice input first');
      return;
    }

    const session = { button, input, recorder: null, stream: null, chunks: [], timer: null, cancelled: false };
    this.session = session;
    button.classList.add('recording');
    button.setAttribute('aria-pressed', 'true');

    try {
      session.stream = await navigator.mediaDevices.getUserMedia({ audio: true });
    } catch (err) {
      this.end(session);
      App.showToast('Microphone access was denied');
      return;
    }
    if (session.cancelled) {
      session.stream.getTracks().forEach((track) => track.stop());
      return;
    }

    session.recorder = new MediaRecorder(session.stream);
    session.recorder.addEventListener('dataavailable', (e) => {
      if (e.data.size) session.chunks.push(e.data);
    });
    session.recorder.addEventListener('stop', () => this.finish(session));
    session.recorder.start();
    session.timer = setTimeout(() => this.stop(), this.MAX_RECORDING_MS);
  },

  stop() {
    const session = this.session;
    if (!session) return;
    this.session = null;
    clearTimeout(session.timer);
    if (session.recorder) {
      session.recorder.stop();
    } else {
      session.cancelled = true;
      this.end(session);
    }
  },

  end(session) {
    session.button.classList.remove('recording');
    session.button.setAttribute('aria-pressed', 'false');
    if (this.session === session) this.session = null;
  },

  async finish(session) {
    session.stream.getTracks().forEach((track) => track.stop());
    this.end(session);

    const { button, input } = session;
    button.classList.add('transcribing');
    button.disabled = true;
    try {
      const blob = new Blob(session.chunks, { type: session.recorder.mimeType });
      const { text } = await api.transcribeAudio(this.toBase64(await this.toWav(blob)));
      this.appendText(input, text.trim());
    } catch (err) {
      console.error('Voice input failed:', err);
      App.showToast(err.message || 'Could not transcribe the recording');
    } finally {
      button.classList.remove('transcribing');
      button.disabled = input.disabled || !this.isSupported();
    }
  },

  appendText(input, text) {
    const existing = input.value.trim();
    input.value = existing ? `${existing} ${text}` : text;
    input.dispatchEvent(new Event('input'));
    input.focus();
  },

  /** Browsers record different containers (WebM, Ogg, MP4), so decode and re-encode to the WAV format the API accepts. */
  async toWav(blob) {
    const context = new (window.AudioContext || window.webkitAudioContext)();
    try {
      const decoded = await context.decodeAudioData(await blob.arrayBuffer());
      const length = Math.max(1, Math.ceil(decoded.duration * this.SAMPLE_RATE));
      const offline = new OfflineAudioContext(1, length, this.SAMPLE_RATE);
      const source = offline.createBufferSource();
      source.buffer = decoded;
      source.connect(offline.destination);
      source.start();
      const rendered = await offline.startRendering();
      return this.encodeWav(rendered.getChannelData(0), this.SAMPLE_RATE);
    } finally {
      context.close();
    }
  },

  encodeWav(samples, sampleRate) {
    const view = new DataView(new ArrayBuffer(44 + samples.length * 2));
    const writeString = (offset, text) => {
      for (let i = 0; i < text.length; i++) view.setUint8(offset + i, text.charCodeAt(i));
    };
    writeString(0, 'RIFF');
    view.setUint32(4, 36 + samples.length * 2, true);
    writeString(8, 'WAVE');
    writeString(12, 'fmt ');
    view.setUint32(16, 16, true);
    view.setUint16(20, 1, true);
    view.setUint16(22, 1, true);
    view.setUint32(24, sampleRate, true);
    view.setUint32(28, sampleRate * 2, true);
    view.setUint16(32, 2, true);
    view.setUint16(34, 16, true);
    writeString(36, 'data');
    view.setUint32(40, samples.length * 2, true);
    for (let i = 0; i < samples.length; i++) {
      const sample = Math.max(-1, Math.min(1, samples[i]));
      view.setInt16(44 + i * 2, sample < 0 ? sample * 0x8000 : sample * 0x7fff, true);
    }
    return view.buffer;
  },

  toBase64(buffer) {
    const bytes = new Uint8Array(buffer);
    let binary = '';
    for (let i = 0; i < bytes.length; i += 0x8000) {
      binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
    }
    return btoa(binary);
  },
};
