// Drives MpvPlayer directly (no YouTube lounge) against real YouTube streams with mpv --ao=null.
// Usage (from /opt/piplayer/cast or the repo dir):
//   PIPLAYER_CAST_AO=null PIPLAYER_RUNTIME_DIR=/tmp/rt PIPLAYER_CAST_DATA=/tmp/data node test/drive-player.mjs
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { Constants, PlaylistRequestHandler } from 'yt-cast-receiver';
import { Mpv } from '../src/mpv.js';
import { MpvPlayer } from '../src/player.js';
import { NowPlaying, runtimeDir } from '../src/nowplaying.js';
import { StateStore } from '../src/state.js';
import { log } from '../src/log.js';

process.env.PIPLAYER_CAST_AO ||= 'null';
const { PLAYER_STATUSES, CLIENTS } = Constants;
const IDS = ['4D7u5KF7SP8', 'fJ9rUzIMcZQ', 'XXXXXXXXXXX', 'dQw4w9WgXcQ']; // 3rd is invalid on purpose
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let failed = 0;
const ok = (c, msg) => { console.log(`${c ? 'PASS' : 'FAIL'}  ${msg}`); if (!c) failed++; };
const readNP = () => JSON.parse(fs.readFileSync(path.join(runtimeDir(), 'nowplaying-cast.json'), 'utf8'));
async function until(fn, ms, step = 250) {
  const end = Date.now() + ms;
  while (Date.now() < end) { try { const v = await fn(); if (v) return v; } catch { /* retry */ } await sleep(step); }
  return false;
}

class ListHandler extends PlaylistRequestHandler {
  async getPreviousNextVideos(target, playlist) {
    const ids = playlist.videoIds;
    const i = ids.indexOf(target.id);
    const mk = (id) => (id ? { id, client: CLIENTS.YTMUSIC, context: { playlistId: playlist.id, index: ids.indexOf(id) } } : null);
    return { previous: mk(ids[i - 1]), next: mk(ids[i + 1]) };
  }
}

const dataDir = process.env.PIPLAYER_CAST_DATA || '/tmp/piplayer-test-data';
const np = new NowPlaying();
const mpv = new Mpv({ sockPath: path.join(runtimeDir(), 'mpv-test.sock'), volume: 70 });
await mpv.start();
const player = new MpvPlayer({ mpv, nowPlaying: np, stateStore: new StateStore(dataDir) });
// Mimic what YouTubeApp does when it adopts a player.
const handler = new ListHandler();
player.setLogger(log);
player.queue.setLogger(log);
player.queue.setRequestHandler(handler);
handler.setLogger(log);
player.on('state', ({ current }) => console.log(`  [state] status=${current.status} pos=${Math.round(current.position)} cur=${current.queue.current?.id}`));
await player.queue.updateByMessage({
  name: 'setPlaylist',
  payload: { listId: 'RDAMVMtest', videoIds: IDS.join(','), currentIndex: '0', videoId: IDS[0] },
}, CLIENTS.YTMUSIC);

// 1. play
console.log('> play', IDS[0]);
ok(await player.play(player.queue.current, 0), 'play() resolved true');
ok(player.status === PLAYER_STATUSES.PLAYING, 'status PLAYING');
let j = readNP();
console.log('  nowplaying:', JSON.stringify(j));
ok(j.source === 'cast' && j.state === 'playing' && j.title && j.artist, 'nowplaying json has title/artist/state=playing');
ok(/Get Lucky/.test(j.title) && /Daft Punk/.test(j.artist) && j.album === 'Random Access Memories', 'YTM metadata: title/artist/album');
const art = await until(() => { const x = readNP(); return x.art && fs.existsSync(x.art) && x.art; }, 20000);
ok(!!art, 'art-cast.jpg written and referenced in json');
if (art) {
  const buf = fs.readFileSync(art);
  ok(buf[0] === 0xff && buf[1] === 0xd8, `art is a JPEG (${buf.length} bytes)`);
  const dims = spawnSync('mpv', ['--no-config', '--no-audio', '--vo=null', '--frames=1', '--term-playing-msg=DIMS ${width}x${height}', art], { encoding: 'utf8' }).stdout.split('\n').find((l) => l.startsWith('DIMS')) || '';
  console.log('  art dims:', dims);
  const m = /(\d+)x(\d+)/.exec(dims);
  ok(m && m[1] === m[2], 'art is square');
}
await sleep(3000);
const p1 = await player.getPosition();
ok(p1 > 1, `position advancing (${p1.toFixed(1)}s)`);

// 2. pause / resume
ok(await player.pause(), 'pause()');
ok(readNP().state === 'paused', 'nowplaying state=paused');
const pp = await player.getPosition(); await sleep(1500);
ok(Math.abs((await player.getPosition()) - pp) < 0.3, 'position frozen while paused');
ok(await player.resume(), 'resume()');
ok(readNP().state === 'playing', 'nowplaying state=playing');

// 3. seek + volume
ok(await player.seek(60), 'seek(60)');
await sleep(1500);
ok((await player.getPosition()) >= 60, `position after seek >= 60 (${(await player.getPosition()).toFixed(1)})`);
ok(await player.setVolume({ level: 35, muted: false }), 'setVolume(35)');
ok((await mpv.get('volume')) === 35, 'mpv volume == 35');
ok((await player.getVolume()).level === 35, 'getVolume() == 35');

// 4. kill mpv mid-play -> recovery
const before = await player.getPosition();
console.log('> kill -9 mpv at', before.toFixed(1));
const oldPid = mpv.proc.pid;
process.kill(oldPid, 'SIGKILL');
const recovered = await until(async () => {
  const pos = await mpv.get('time-pos');
  return typeof pos === 'number' && !(await mpv.get('pause')) && pos;
}, 30000, 500);
ok(mpv.proc && mpv.proc.pid !== oldPid, 'mpv has a new pid');
ok(!!recovered, `mpv respawned and playing again (pos ${recovered ? recovered.toFixed(1) : '-'})`);
ok(recovered && recovered >= before - 2, 'resumed near previous position, not from 0');
ok(readNP().state === 'playing', 'nowplaying still playing after recovery');

// 5. next (-> id[1], real) then next over invalid id (-> skip to id[3])
console.log('> next');
ok(await player.next(), 'next() ok');
j = readNP();
console.log('  nowplaying:', JSON.stringify(j));
ok(/Bohemian Rhapsody/.test(j.title), 'nowplaying updated to track 2');
console.log('> next over an invalid video id (should log failure and skip)');
await player.next(); // id[2] invalid -> fails -> auto skip to id[3]
const skipped = await until(() => /Never Gonna Give You Up/i.test(readNP().title) && readNP().state === 'playing', 90000, 500);
ok(!!skipped, 'bad video skipped, next one playing: ' + readNP().title);

// 6. stop
ok(await player.stop(), 'stop()');
const st = await until(() => readNP().state === 'stopped', 5000);
ok(!!st, 'nowplaying state=stopped after stop()');
ok(player.status === PLAYER_STATUSES.STOPPED, 'status STOPPED');

player.dispose();
await mpv.shutdown();
console.log(failed ? `\n${failed} FAILED` : '\nALL PASSED');
process.exit(failed ? 1 : 0);
