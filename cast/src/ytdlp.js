// Stream resolution via yt-dlp. One `-J` call yields both the direct audio URL and the
// metadata (track/artist/album/thumbnails), so "now playing" costs no extra request.
// We resolve ourselves (instead of mpv's ytdl_hook) so we control timeouts, retries,
// caching/prefetch and metadata, and so a broken video fails fast with a clear error.
import { spawn } from 'node:child_process';
import { log } from './log.js';

const YTDLP = process.env.PIPLAYER_YTDLP || '/opt/piplayer/cast/venv/bin/yt-dlp';
const FORMAT = process.env.PIPLAYER_CAST_FORMAT || 'bestaudio[acodec=opus]/bestaudio[ext=m4a]/bestaudio/best';
const JS_RUNTIME = process.env.PIPLAYER_CAST_JS_RUNTIME || 'node';
const TIMEOUT_MS = 60000;
const CACHE_TTL_MS = 20 * 60 * 1000;

const cache = new Map();     // id -> {at, info}
const inflight = new Map();  // id -> Promise

function runYtdlp(args) {
  return new Promise((resolve, reject) => {
    const p = spawn(YTDLP, args, { stdio: ['ignore', 'pipe', 'pipe'] });
    let out = '';
    let err = '';
    p.stdout.on('data', (d) => { out += d; });
    p.stderr.on('data', (d) => { err += d; if (err.length > 8000) err = err.slice(-8000); });
    const t = setTimeout(() => { p.kill('SIGKILL'); }, TIMEOUT_MS);
    p.on('error', (e) => { clearTimeout(t); reject(e); });
    p.on('close', (code, sig) => {
      clearTimeout(t);
      if (code === 0) return resolve(out);
      const lines = err.trim().split('\n');
      const lastErr = lines.filter((l) => /ERROR/.test(l)).pop() || lines.pop();
      reject(new Error(`yt-dlp ${sig || 'exit ' + code}: ${lastErr}`));
    });
  });
}

function cleanArtist(s) {
  return (s || '').replace(/\s+-\s+Topic$/i, '').trim();
}

function pickThumbnails(j) {
  const t = (j.thumbnails || []).filter((x) => x.url);
  // 1) real square album art if yt-dlp ever exposes it (googleusercontent/ggpht).
  const sq = t.filter((x) => /googleusercontent\.com|ggpht\.com/.test(x.url))
    .sort((a, b) => (b.width || 0) - (a.width || 0)).map((x) => x.url);
  // 2) ytimg: for YTM art tracks maxresdefault/hq720 is the square art pillarboxed into
  //    16:9 (centre-cropped to a square later); hqdefault/sddefault are 4:3 with black bars,
  //    so they are only last-resort fallbacks.
  const id = j.id;
  const base = id ? `https://i.ytimg.com/vi/${id}/` : null;
  const ytimg = base ? ['maxresdefault.jpg', 'hq720.jpg', 'sddefault.jpg', 'hqdefault.jpg'].map((n) => base + n) : [];
  const urls = [...sq, ...ytimg];
  if (j.thumbnail) urls.push(j.thumbnail);
  return [...new Set(urls)];
}

function normalize(j, id) {
  const artists = Array.isArray(j.artists) && j.artists.length ? j.artists.join(', ') : j.artist;
  return {
    id,
    url: j.url,
    headers: j.http_headers || {},
    duration: Number(j.duration) || 0,
    title: j.track || j.title || id,
    artist: cleanArtist(artists || j.creator || j.uploader || j.channel),
    album: j.album || '',
    thumbnails: pickThumbnails(j),
    acodec: j.acodec,
    abr: j.abr,
  };
}

async function resolveOnce(id, music) {
  const page = music ? `https://music.youtube.com/watch?v=${id}` : `https://www.youtube.com/watch?v=${id}`;
  const args = [
    '-J', '--no-playlist', '--no-warnings', '--no-update', '--ignore-config',
    '-f', FORMAT,
    '--js-runtimes', JS_RUNTIME,
    '--socket-timeout', '15', '--retries', '2', '--extractor-retries', '2',
    page,
  ];
  const out = await runYtdlp(args);
  const j = JSON.parse(out);
  if (!j.url) throw new Error('yt-dlp returned no stream url');
  return normalize(j, id);
}

export function resolve(id, { music = false, fresh = false } = {}) {
  const hit = cache.get(id);
  if (!fresh && hit && Date.now() - hit.at < CACHE_TTL_MS) return Promise.resolve(hit.info);
  if (inflight.has(id)) return inflight.get(id);
  const p = (async () => {
    let lastErr;
    for (let attempt = 1; attempt <= 3; attempt++) {
      try {
        const t0 = Date.now();
        const info = await resolveOnce(id, music);
        log.info(`[yt-dlp] ${id} resolved in ${Date.now() - t0}ms: "${info.artist} - ${info.title}" (${info.acodec}, ${Math.round(info.abr || 0)}k)`);
        cache.set(id, { at: Date.now(), info });
        if (cache.size > 20) cache.delete(cache.keys().next().value);
        return info;
      } catch (e) {
        lastErr = e;
        log.warn(`[yt-dlp] ${id} attempt ${attempt} failed: ${e.message}`);
        if (/unavailable|private|removed|not available|copyright|terminated|age/i.test(e.message)) break;
        await new Promise((r) => setTimeout(r, 1000 * attempt));
      }
    }
    throw lastErr;
  })().finally(() => inflight.delete(id));
  inflight.set(id, p);
  return p;
}

export function invalidate(id) { cache.delete(id); }
