// Post-install patch for yt-cast-receiver@2.1.0 (pinned in package-lock.json).
// The library only exposes the pairing-code ("Link with TV code") service of the YouTube
// session; the YouTube Music session has its own screen and its own code. This lets
// receiver.getPairingCodeRequestService('YTMUSIC') return the Music one. Failing to patch is
// non-fatal (we then only get the YouTube code).
import fs from 'node:fs';
import path from 'node:path';

const root = process.argv[2] || path.resolve(new URL('..', import.meta.url).pathname);
const base = path.join(root, 'node_modules/yt-cast-receiver/dist/lib');
const edits = [
  ['app/YouTubeApp.js',
    /getPairingCodeRequestService\(\) \{\n(\s*)return (.*?)\['YT'\]\.pairingCodeRequestService;/,
    "getPairingCodeRequestService(key = 'YT') {\n$1return $2[key].pairingCodeRequestService;"],
  ['YouTubeCastReceiver.js',
    /getPairingCodeRequestService\(\) \{\n(\s*)return (.*?)\.getPairingCodeRequestService\(\);/,
    'getPairingCodeRequestService(key) {\n$1return $2.getPairingCodeRequestService(key);'],
];
let ok = true;
for (const [file, re, rep] of edits) {
  const p = path.join(base, file);
  let s;
  try { s = fs.readFileSync(p, 'utf8'); } catch { console.warn(`patch-lib: ${file} missing`); ok = false; continue; }
  if (s.includes('getPairingCodeRequestService(key')) continue; // already patched
  if (!re.test(s)) { console.warn(`patch-lib: pattern not found in ${file}`); ok = false; continue; }
  fs.writeFileSync(p, s.replace(re, rep));
}
console.log(ok ? 'patch-lib: ok' : 'patch-lib: WARNING not fully applied (YouTube Music manual code unavailable)');
