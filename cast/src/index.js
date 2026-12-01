// PiPlayer cast receiver: YouTube / YouTube Music "Cast" target backed by mpv + yt-dlp.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import YouTubeCastReceiver from 'yt-cast-receiver';
import { log } from './log.js';
import { JsonDataStore } from './datastore.js';
import { NowPlaying, runtimeDir } from './nowplaying.js';
import { StateStore } from './state.js';
import { Mpv } from './mpv.js';
import { MpvPlayer } from './player.js';

const NAME = (process.env.PIPLAYER_NAME || 'PiPlayer').trim() || 'PiPlayer';
const DATA_DIR = process.env.PIPLAYER_CAST_DATA || path.join(process.env.HOME || os.homedir(), '.local/share/piplayer/cast');
const PORT = Number(process.env.PIPLAYER_CAST_PORT || 3000);

const np = new NowPlaying();
const stateStore = new StateStore(DATA_DIR);
const dataStore = new JsonDataStore(DATA_DIR);
const pairFile = path.join(runtimeDir(), 'cast-pairing-code.txt');

let shuttingDown = false;
let mpv;
let player;
let receiver;

process.on('unhandledRejection', (e) => log.error('unhandledRejection:', e));
process.on('uncaughtException', (e) => log.error('uncaughtException:', e));

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const pairingCodes = {};
function writePairing(key, label, code) {
  pairingCodes[key] = `${label}: ${code}`;
  try { fs.writeFileSync(pairFile, Object.values(pairingCodes).join('\n') + '\n'); } catch { /* ignore */ }
}

async function startReceiver() {
  player = new MpvPlayer({ mpv, nowPlaying: np, stateStore });
  receiver = new YouTubeCastReceiver(player, {
    dial: { port: PORT },
    device: { name: NAME, screenName: NAME },
    // Keep playing when the phone locks / closes the app / leaves Wi-Fi (implicit disconnect);
    // only stop when the user explicitly taps "stop casting".
    app: { enableAutoplayOnConnect: true, resetPlayerOnDisconnectPolicy: 'allExplicitlyDisconnected' },
    dataStore,
    logger: log,
    logLevel: process.env.PIPLAYER_CAST_LOG || 'info',
  });
  const dead = new Promise((resolve) => {
    receiver.on('terminate', (e) => { log.error('[receiver] terminated:', e); resolve('terminate'); });
  });
  receiver.on('error', (e) => log.error('[receiver] error:', e));
  receiver.on('senderConnect', (s) => log.info(`[receiver] sender connected: ${s.name}`));
  receiver.on('senderDisconnect', (s, implicit) => log.info(`[receiver] sender disconnected: ${s.name} (implicit=${implicit})`));

  await receiver.start();
  log.info(`[receiver] "${NAME}" running; DIAL on tcp/${PORT}`);

  // "Link with TV code": the YouTube and YouTube Music sessions are separate screens with
  // their own codes (YTMUSIC needs scripts/patch-lib.mjs; without it we only get YouTube's).
  const seen = new Set();
  for (const [key, label] of [['YT', 'YouTube'], ['YTMUSIC', 'YouTube Music']]) {
    try {
      const svc = receiver.getPairingCodeRequestService(key);
      if (!svc || seen.has(svc)) continue;
      seen.add(svc);
      svc.on('response', (code) => {
        log.info(`[pairing] ${label} "Link with TV code" for ${NAME}: ${code}  (app > Cast > Link with TV code; refreshes every 5 min)`);
        writePairing(key, label, code);
      });
      svc.on('error', (e) => log.warn(`[pairing] ${label} code request failed:`, e.message));
      svc.start();
    } catch (e) {
      log.warn(`[pairing] ${label} unavailable:`, e.message);
    }
  }
  return dead;
}

async function stopReceiver() {
  try { await receiver?.stop(); } catch (e) { log.warn('[receiver] stop:', e.message); }
  try { player?.dispose(); } catch { /* ignore */ }
  receiver = null;
  player = null;
}

async function supervise() {
  let delay = 2000;
  while (!shuttingDown) {
    const t0 = Date.now();
    try {
      await startReceiver();
    } catch (e) {
      log.error('[receiver] start failed:', e);
    }
    if (shuttingDown) break;
    await stopReceiver();
    np.stopped();
    if (Date.now() - t0 > 120000) delay = 2000; // was healthy for a while
    log.info(`[receiver] reconnecting in ${Math.round(delay / 1000)}s`);
    await sleep(delay);
    delay = Math.min(delay * 2, 60000);
  }
}

async function shutdown(sig) {
  if (shuttingDown) return;
  shuttingDown = true;
  log.info(`[main] ${sig}, shutting down`);
  np.stopped();
  await Promise.race([stopReceiver(), sleep(3000)]);
  await mpv?.shutdown().catch(() => {});
  process.exit(0);
}
process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));

async function main() {
  log.info(`[main] piplayer-cast starting (name="${NAME}", data=${DATA_DIR})`);
  np.stopped(); // clear any stale state from a previous run
  const st = stateStore.load();
  mpv = new Mpv({ sockPath: path.join(runtimeDir(), 'mpv-cast.sock'), volume: st.volume, mute: st.muted });
  await mpv.start();
  await supervise();
}

main().catch((e) => { log.error('fatal:', e); process.exit(1); });
