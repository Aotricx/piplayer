// Now-playing writer per ARCHITECTURE.md: atomic JSON in $RUNTIME/piplayer/nowplaying-cast.json
// plus art-cast.jpg. Never throws (display is best-effort).
import fs from 'node:fs';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { log } from './log.js';

const SOURCE = 'cast';

export function runtimeDir() {
  if (process.env.PIPLAYER_RUNTIME_DIR) return process.env.PIPLAYER_RUNTIME_DIR;
  const x = process.env.XDG_RUNTIME_DIR || '/run/user/1000';
  return path.join(x, 'piplayer');
}

function atomicWrite(file, data) {
  const tmp = `${file}.${process.pid}.tmp`;
  fs.writeFileSync(tmp, data);
  fs.renameSync(tmp, file);
}

export class NowPlaying {
  constructor() {
    this.dir = runtimeDir();
    this.jsonPath = path.join(this.dir, `nowplaying-${SOURCE}.json`);
    this.artPath = path.join(this.dir, `art-${SOURCE}.jpg`);
    this.meta = { title: '', artist: '', album: '' };
    this.state = 'stopped';
    this.art = '';
    this.artToken = 0;
    try { fs.mkdirSync(this.dir, { recursive: true, mode: 0o755 }); } catch (e) { log.warn('nowplaying mkdir:', e.message); }
  }

  #write() {
    const doc = {
      source: SOURCE,
      state: this.state,
      title: this.meta.title || '',
      artist: this.meta.artist || '',
      album: this.meta.album || '',
      art: this.art || '',
      updated: Date.now() / 1000,
    };
    try { atomicWrite(this.jsonPath, JSON.stringify(doc)); } catch (e) { log.warn('nowplaying write:', e.message); }
  }

  /** New track: publish text immediately, art follows when downloaded. */
  track(meta, thumbnailUrls, state = 'playing') {
    this.meta = { title: meta.title, artist: meta.artist, album: meta.album };
    this.state = state;
    this.art = '';
    this.#write();
    const token = ++this.artToken;
    if (thumbnailUrls && thumbnailUrls.length) {
      this.#fetchArt(thumbnailUrls, token).catch((e) => log.warn('art:', e.message));
    }
  }

  setState(state) {
    if (this.state === state) return;
    this.state = state;
    this.#write();
  }

  stopped() {
    this.artToken++;
    this.state = 'stopped';
    this.#write();
  }

  async #fetchArt(urls, token) {
    const raw = path.join(this.dir, `.art-cast-raw.${process.pid}.${token}`);
    let sq = null;
    try {
      for (const url of urls) {
        try {
          const res = await fetch(url, { signal: AbortSignal.timeout(10000) });
          if (!res.ok) continue;
          const buf = Buffer.from(await res.arrayBuffer());
          if (buf.length < 500) continue;
          if (token !== this.artToken) return;
          fs.writeFileSync(raw, buf);
          sq = await squareCrop(raw, this.dir, token).catch((e) => { log.debug('art crop failed:', e.message); return null; });
          if (token !== this.artToken) return;
          fs.renameSync(sq || raw, this.artPath);
          sq = null;
          this.art = this.artPath;
          this.#write();
          return;
        } catch (e) {
          log.debug('art url failed', url, e.message);
        }
      }
    } finally {
      for (const f of [raw, sq]) { if (f) { try { fs.unlinkSync(f); } catch { /* gone */ } } }
    }
  }
}

// Letterboxed 16:9 thumbnails (typical for YTM "art tracks") -> centre square, via mpv's
// image output so we need no extra packages (no ffmpeg/imagemagick on the image).
// Only attempted when the source is clearly wider than tall; any failure keeps the original.
async function squareCrop(src, dir, token) {
  const dims = await probeDims(src);
  if (!dims || dims.w / dims.h < 1.3) return null;
  const outDir = fs.mkdtempSync(path.join(dir, '.crop-'));
  try {
    await run(process.env.PIPLAYER_MPV || 'mpv', [
      '--no-config', '--really-quiet', '--no-audio', '--vo=image', '--vo-image-format=jpg',
      '--vo-image-jpeg-quality=92', `--vo-image-outdir=${outDir}`, '--frames=1',
      '--vf=lavfi=[crop=w=min(iw\\,ih):h=min(iw\\,ih)]', '--no-terminal', src,
    ], 15000);
    const f = fs.readdirSync(outDir).find((n) => n.endsWith('.jpg'));
    if (!f) return null;
    const out = path.join(dir, `.art-cast-sq.${process.pid}.${token}`);
    fs.renameSync(path.join(outDir, f), out);
    return out;
  } finally {
    try { fs.rmSync(outDir, { recursive: true, force: true }); } catch { /* ignore */ }
  }
}

async function probeDims(file) {
  const out = await run(process.env.PIPLAYER_MPV || 'mpv', [
    '--no-config', '--no-audio', '--vo=null', '--frames=1',
    '--term-playing-msg=DIMS ${width}x${height}', file,
  ], 15000, true);
  const m = /DIMS (\d+)x(\d+)/.exec(out);
  return m ? { w: +m[1], h: +m[2] } : null;
}

function run(cmd, args, timeoutMs, capture = false) {
  return new Promise((resolve, reject) => {
    const p = spawn(cmd, args, { stdio: ['ignore', 'pipe', 'pipe'] });
    let out = '';
    p.stdout.on('data', (d) => { out += d; });
    p.stderr.on('data', (d) => { if (capture) out += d; });
    const t = setTimeout(() => p.kill('SIGKILL'), timeoutMs);
    p.on('error', (e) => { clearTimeout(t); reject(e); });
    p.on('close', (code) => { clearTimeout(t); code === 0 || capture ? resolve(out) : reject(new Error(`${cmd} exit ${code}`)); });
  });
}
