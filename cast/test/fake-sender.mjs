// Minimal fake YouTube/YouTube Music "phone" for testing the receiver without a real phone:
// node test/fake-sender.mjs <pairing code from the receiver log> <cl|m> [videoId,videoId,...]
// (use theme cl with the YouTube code, m with the YouTube Music code). Runs a ~60s scripted session.
import { randomUUID } from 'node:crypto';
const code = process.argv[2].replace(/\s|-/g, '');
const THEME = process.argv[3] || 'm';
const vids = (process.argv[4] || '4D7u5KF7SP8,fJ9rUzIMcZQ').split(',');
const base = 'https://www.youtube.com/api/lounge';
const form = (o) => new URLSearchParams(o).toString();
const H = { 'content-type': 'application/x-www-form-urlencoded', 'user-agent': 'Mozilla/5.0' };

let r = await fetch(`${base}/pairing/get_screen`, { method: 'POST', headers: H, body: form({ pairing_code: code }) });
const scr = (await r.json()).screen;
console.log('screen:', scr.name, scr.screenId, 'token?', !!scr.loungeToken);
const id = randomUUID();
const common = { VER: 8, CVER: 1, device: 'REMOTE_CONTROL', app: 'ytios-phone-20.00.0', name: 'TestPhone', id, 'mdx-version': 3,
  loungeIdToken: scr.loungeToken, theme: THEME, capabilities: 'que,dsdtr,atp', ui: 1, zx: 'abc' + Date.now() };
let rid = 1;
r = await fetch(`${base}/bc/bind?${form({ ...common, RID: rid++ })}`, { method: 'POST', headers: H, body: form({ count: 0 }) });
const txt = await r.text();
const sid = /"c","([^"]+)"/.exec(txt)?.[1];
const gsid = r.headers.get('x-http-session-id') || /"S","([^"]+)"/.exec(txt)?.[1];
console.log('bind status', r.status, 'SID', sid, 'gsessionid', gsid);
if (!sid) { console.log(txt.slice(0, 500)); process.exit(1); }
let ofs = 0;
async function cmd(name, payload = {}) {
  const body = { count: 1, ofs: ofs++, [`req0__sc`]: name };
  for (const [k, v] of Object.entries(payload)) body[`req0_${k}`] = v;
  const rr = await fetch(`${base}/bc/bind?${form({ ...common, SID: sid, gsessionid: gsid, RID: rid++, AID: 0 })}`, { method: 'POST', headers: H, body: form(body) });
  console.log('cmd', name, rr.status);
}
// long-poll receive in background to see state events
(async () => {
  let aid = 0;
  for (;;) {
    try {
      const rr = await fetch(`${base}/bc/bind?${form({ ...common, SID: sid, gsessionid: gsid, RID: 'rpc', AID: aid, CI: 0, TYPE: 'xmlhttp' })}`, { headers: H });
      const t = await rr.text();
      const m = [...t.matchAll(/\[(\d+),\["(\w+)"/g)];
      for (const x of m) { aid = Math.max(aid, +x[1]); if (!/noop/.test(x[2])) console.log('<-', x[2], (t.match(new RegExp(`\\["${x[2]}",[^\\]]*\\]?`)) || [''])[0].slice(0, 160)); }
      if (!rr.ok) { console.log('poll', rr.status); await new Promise((r) => setTimeout(r, 2000)); }
    } catch (e) { console.log('poll err', e.message); await new Promise((r) => setTimeout(r, 2000)); }
  }
})();
await new Promise((r) => setTimeout(r, 1500));
await cmd('setPlaylist', { videoId: vids[0], videoIds: vids.join(','), currentIndex: 0, listId: 'RDAMVM' + vids[0], audioOnly: 'true', params: '', playerParams: '', currentTime: 0 });
await new Promise((r) => setTimeout(r, 25000));
await cmd('pause');
await new Promise((r) => setTimeout(r, 4000));
await cmd('play');
await new Promise((r) => setTimeout(r, 4000));
await cmd('setVolume', { volume: 42 });
await cmd('seekTo', { newTime: 100 });
await new Promise((r) => setTimeout(r, 4000));
await cmd('next');
await new Promise((r) => setTimeout(r, 12000));
await cmd('stopVideo');
await new Promise((r) => setTimeout(r, 3000));
process.exit(0);
