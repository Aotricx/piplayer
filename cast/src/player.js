// yt-cast-receiver Player backed by mpv (audio only) + yt-dlp stream resolution.
import { Player, Constants } from 'yt-cast-receiver';
import { resolve, invalidate } from './ytdlp.js';
import { log } from './log.js';

const { PLAYER_STATUSES } = Constants;
const LOAD_TIMEOUT_MS = 30000;
const MAX_CONSECUTIVE_FAILURES = 5;
const STOPPED_DEBOUNCE_MS = 1500; // don't flash "stopped" between tracks

export class MpvPlayer extends Player {
  #mpv;
  #np;
  #state; // {volume, muted} persistence
  #gen = 0;
  #cur = null;          // {video, info}
  #loaded = false;
  #lastPos = 0;
  #posTimer = null;
  #stoppedTimer = null;
  #prefetchTimer = null;
  #prefetched = null;
  #latePrefetched = false;
  #failures = 0;
  #midRetries = 0;
  #abortLoad = null;
  #disposed = false;
  #onFileLoaded; #onEnd; #onExit; #onRestarted; #onProp;

  constructor({ mpv, nowPlaying, stateStore }) {
    super();
    this.#mpv = mpv;
    this.#np = nowPlaying;
    this.#state = stateStore;

    this.#onEnd = ({ reason, error }) => this.#handleEndFile(reason, error);
    this.#onExit = () => { /* position kept in #lastPos; recovery happens on 'restarted' */ };
    this.#onRestarted = () => this.#recoverAfterRestart().catch((e) => log.error('[player] recovery failed:', e.message));
    this.#onProp = (name) => {
      if (name === 'volume' || name === 'mute') this.#state.save(mpv.props.volume, !!mpv.props.mute);
    };
    mpv.on('end-file', this.#onEnd);
    mpv.on('exit', this.#onExit);
    mpv.on('restarted', this.#onRestarted);
    mpv.on('prop', this.#onProp);

    this.#posTimer = setInterval(() => this.#pollPos(), 1000);
    this.#posTimer.unref?.();
  }

  dispose() {
    this.#disposed = true;
    this.#gen++;
    clearInterval(this.#posTimer);
    clearTimeout(this.#stoppedTimer);
    clearTimeout(this.#prefetchTimer);
    this.#mpv.off('end-file', this.#onEnd);
    this.#mpv.off('exit', this.#onExit);
    this.#mpv.off('restarted', this.#onRestarted);
    this.#mpv.off('prop', this.#onProp);
  }

  // ---- Player abstract API -------------------------------------------------

  async doPlay(video, position) {
    const gen = ++this.#gen;
    clearTimeout(this.#stoppedTimer);
    clearTimeout(this.#prefetchTimer);
    this.#loaded = false;
    this.#midRetries = 0;
    this.#latePrefetched = false;
    this.#cur = { video, info: null };
    this.#lastPos = position || 0;
    const music = video.client?.key === 'YTMUSIC';

    try {
      let info = this.#takePrefetched(video.id) || await resolve(video.id, { music });
      if (gen !== this.#gen) return false;
      this.#cur.info = info;
      try {
        await this.#load(info, position, gen);
      } catch (e) {
        if (gen !== this.#gen) return false;
        log.warn(`[player] load failed (${e.message}); retrying with fresh stream URL`);
        invalidate(video.id);
        info = await resolve(video.id, { music, fresh: true });
        if (gen !== this.#gen) return false;
        this.#cur.info = info;
        await this.#load(info, position, gen);
      }
      if (gen !== this.#gen) return false;
      this.#failures = 0;
      this.#afterLoaded(info);
      return true;
    } catch (e) {
      if (gen !== this.#gen) return false;
      return this.#fail(video, e);
    }
  }

  async doPause() {
    try { await this.#mpv.set('pause', true); } catch (e) { log.warn('[player] pause:', e.message); return false; }
    this.#np.setState('paused');
    return true;
  }

  async doResume() {
    try { await this.#mpv.set('pause', false); } catch (e) { log.warn('[player] resume:', e.message); return false; }
    this.#np.setState('playing');
    return true;
  }

  async doStop() {
    this.#gen++;
    this.#abortLoad?.(new Error('stopped'));
    clearTimeout(this.#prefetchTimer);
    this.#loaded = false;
    try { await this.#mpv.stop(); } catch (e) { log.debug('[player] stop:', e.message); }
    this.#scheduleStopped();
    return true;
  }

  async doSeek(position) {
    try {
      await this.#mpv.command('seek', position, 'absolute');
      this.#lastPos = position;
      return true;
    } catch (e) {
      log.warn('[player] seek:', e.message);
      return false;
    }
  }

  async doSetVolume(volume) {
    try {
      await this.#mpv.set('volume', Math.max(0, Math.min(100, Math.round(volume.level))));
      await this.#mpv.set('mute', !!volume.muted);
      return true;
    } catch (e) {
      log.warn('[player] volume:', e.message);
      return false;
    }
  }

  async doGetVolume() {
    return { level: Math.round(this.#mpv.props.volume ?? 100), muted: !!this.#mpv.props.mute };
  }

  async doGetPosition() {
    if (!this.#loaded) return this.#lastPos || 0;
    try {
      const p = await this.#mpv.get('time-pos');
      if (typeof p === 'number') this.#lastPos = p;
    } catch { /* use cached */ }
    return this.#lastPos || 0;
  }

  async doGetDuration() {
    if (this.#cur?.info?.duration) return this.#cur.info.duration;
    try { return Number(await this.#mpv.get('duration')) || 0; } catch { return 0; }
  }

  // ---- internals -----------------------------------------------------------

  async #load(info, position, gen) {
    const m = this.#mpv;
    const ua = info.headers['User-Agent'] || info.headers['user-agent'];
    if (ua) await m.set('user-agent', ua);
    await m.set('pause', false);
    const opts = {};
    if (position && position > 1) opts.start = String(position);

    const loaded = new Promise((res, rej) => {
      const cleanup = () => {
        clearTimeout(timer);
        m.off('file-loaded', onLoaded);
        m.off('end-file', onEnd);
        m.off('exit', onExit);
        this.#abortLoad = null;
      };
      const onLoaded = () => { cleanup(); res(); };
      const onEnd = ({ reason, error }) => {
        if (reason === 'error') { cleanup(); rej(new Error(`mpv: ${error || 'load error'}`)); }
      };
      const onExit = () => { cleanup(); rej(new Error('mpv exited while loading')); };
      const timer = setTimeout(() => { cleanup(); rej(new Error('load timeout')); }, LOAD_TIMEOUT_MS);
      this.#abortLoad = (e) => { cleanup(); rej(e); };
      m.on('file-loaded', onLoaded);
      m.on('end-file', onEnd);
      m.on('exit', onExit);
    });
    loaded.catch(() => {}); // avoid unhandled if we throw before awaiting
    await m.command('loadfile', info.url, 'replace', -1, opts);
    await loaded;
    if (gen !== this.#gen) throw new Error('superseded');
    this.#loaded = true;
  }

  #afterLoaded(info) {
    this.#np.track({ title: info.title, artist: info.artist, album: info.album }, info.thumbnails, 'playing');
    clearTimeout(this.#prefetchTimer);
    this.#prefetchTimer = setTimeout(() => this.#prefetchNext(), 5000);
    this.#prefetchTimer.unref?.();
  }

  #prefetchNext() {
    try {
      const q = this.queue.getState();
      const nxt = q.next || (this.autoplayMode === Constants.AUTOPLAY_MODES.ENABLED ? q.autoplay : null);
      if (!nxt || nxt.id === this.#cur?.video?.id) return;
      resolve(nxt.id, { music: nxt.client?.key === 'YTMUSIC' })
        .then((info) => { this.#prefetched = { id: nxt.id, info }; })
        .catch((e) => log.debug('[player] prefetch failed:', e.message));
    } catch (e) { log.debug('[player] prefetch error:', e.message); }
  }

  #takePrefetched(id) {
    const p = this.#prefetched;
    this.#prefetched = null;
    return p && p.id === id ? p.info : null;
  }

  async #pollPos() {
    if (!this.#loaded || this.#disposed) return;
    try {
      const p = await this.#mpv.get('time-pos');
      if (typeof p === 'number') this.#lastPos = p;
      // Late prefetch for long tracks.
      const d = this.#cur?.info?.duration;
      if (d && d - this.#lastPos < 45 && !this.#latePrefetched) {
        this.#latePrefetched = true;
        this.#prefetchNext();
      }
    } catch { /* mpv gone; recovery path handles it */ }
  }

  #scheduleStopped() {
    clearTimeout(this.#stoppedTimer);
    this.#stoppedTimer = setTimeout(() => this.#np.stopped(), STOPPED_DEBOUNCE_MS);
  }

  #fail(video, err) {
    log.error(`[player] cannot play ${video.id}: ${err.message}`);
    this.#loaded = false;
    this.#failures++;
    if (this.#failures > MAX_CONSECUTIVE_FAILURES) {
      log.error(`[player] ${this.#failures} consecutive failures, giving up until next command`);
      this.#failures = 0;
      this.#np.stopped();
      return false;
    }
    // Skip to the next queue item (or stop if there is none).
    const gen = this.#gen;
    setTimeout(() => {
      if (gen !== this.#gen || this.#disposed) return;
      log.info('[player] skipping to next after failure');
      this.next().catch((e) => log.error('[player] skip failed:', e.message));
    }, 500);
    return false;
  }

  #handleEndFile(reason, error) {
    if (!this.#loaded || this.#disposed) return;
    if (reason === 'eof') {
      this.#loaded = false;
      log.info('[player] track finished');
      this.next().catch((e) => log.error('[player] next after eof failed:', e.message));
    } else if (reason === 'error') {
      this.#loaded = false;
      this.#midStreamError(error).catch((e) => log.error('[player] mid-stream recovery failed:', e.message));
    } else if (reason === 'quit') {
      this.#loaded = false;
    }
    // 'stop' / 'redirect': we caused it.
  }

  async #midStreamError(error) {
    const cur = this.#cur;
    if (!cur) return;
    const gen = this.#gen;
    log.warn(`[player] stream error mid-track (${error}); attempt ${this.#midRetries + 1}`);
    if (this.#midRetries++ >= 2) {
      this.#fail(cur.video, new Error(`stream keeps failing (${error})`));
      return;
    }
    invalidate(cur.video.id);
    try {
      const info = await resolve(cur.video.id, { music: cur.video.client?.key === 'YTMUSIC', fresh: true });
      if (gen !== this.#gen) return;
      cur.info = info;
      await this.#load(info, this.#lastPos, gen);
    } catch (e) {
      if (gen === this.#gen) this.#fail(cur.video, e);
    }
  }

  async #recoverAfterRestart() {
    const cur = this.#cur;
    const st = this.status;
    if (this.#disposed || !cur?.info || (st !== PLAYER_STATUSES.PLAYING && st !== PLAYER_STATUSES.PAUSED)) return;
    const gen = this.#gen;
    const pos = this.#lastPos;
    log.info(`[player] mpv restarted; resuming ${cur.video.id} @ ${pos.toFixed(1)}s`);
    this.#loaded = false;
    try {
      await this.#load(cur.info, pos, gen);
    } catch (e) {
      if (gen !== this.#gen) return;
      log.warn('[player] resume with old URL failed, refreshing:', e.message);
      invalidate(cur.video.id);
      const info = await resolve(cur.video.id, { music: cur.video.client?.key === 'YTMUSIC', fresh: true });
      if (gen !== this.#gen) return;
      cur.info = info;
      await this.#load(info, pos, gen);
    }
    if (st === PLAYER_STATUSES.PAUSED) await this.#mpv.set('pause', true);
    else this.#np.setState('playing');
  }
}
