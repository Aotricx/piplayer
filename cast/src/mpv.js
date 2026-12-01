// mpv controller over JSON IPC. Owns the mpv child process: spawns it, reconnects the
// socket, and respawns it (with backoff) if it dies. Emits:
//   'file-loaded', 'end-file' ({reason, error}), 'prop' (name, value), 'exit', 'restarted'
import { spawn } from 'node:child_process';
import net from 'node:net';
import fs from 'node:fs';
import path from 'node:path';
import { EventEmitter } from 'node:events';
import { log } from './log.js';

const OBSERVED = ['pause', 'time-pos', 'duration', 'volume', 'mute', 'idle-active', 'core-idle'];

export class Mpv extends EventEmitter {
  constructor({ sockPath, volume = 100, mute = false }) {
    super();
    this.sockPath = sockPath;
    this.props = { volume, mute, pause: false, 'time-pos': 0, duration: 0 };
    this.proc = null;
    this.sock = null;
    this.reqId = 0;
    this.pending = new Map();
    this.closing = false;
    this.ready = false;
    this.restartDelay = 500;
    this.starts = 0;
    fs.mkdirSync(path.dirname(sockPath), { recursive: true });
  }

  static args(sockPath, volume, mute) {
    const ao = process.env.PIPLAYER_CAST_AO || 'pipewire,pulse,alsa';
    return [
      '--no-config', '--no-video', '--idle=yes', '--force-window=no', '--no-terminal',
      '--ytdl=no', '--load-scripts=no', '--osc=no', '--input-default-bindings=no',
      `--ao=${ao}`, '--audio-client-name=PiPlayer', '--title=piplayer-cast',
      '--audio-display=no', '--gapless-audio=yes', '--keep-open=no',
      '--cache=yes', '--demuxer-max-bytes=32MiB', '--demuxer-readahead-secs=60',
      '--network-timeout=20',
      '--stream-lavf-o=reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_delay_max=5',
      '--replaygain=no', '--volume-max=100',
      `--volume=${volume}`, `--mute=${mute ? 'yes' : 'no'}`,
      `--input-ipc-server=${sockPath}`,
    ];
  }

  async start() {
    this.closing = false;
    await this.#spawn();
  }

  async #spawn() {
    try { fs.unlinkSync(this.sockPath); } catch { /* none */ }
    const bin = process.env.PIPLAYER_MPV || 'mpv';
    const args = Mpv.args(this.sockPath, this.props.volume, this.props.mute);
    log.info(`[mpv] starting (${++this.starts}): ${bin} ao=${process.env.PIPLAYER_CAST_AO || 'pipewire,pulse,alsa'}`);
    const proc = spawn(bin, args, { stdio: ['ignore', 'ignore', 'pipe'] });
    this.proc = proc;
    proc.stderr.on('data', (d) => {
      const s = String(d).trim();
      if (s) log.warn('[mpv]', s.slice(0, 500));
    });
    proc.on('error', (e) => log.error('[mpv] spawn error:', e.message));
    proc.on('exit', (code, sig) => {
      if (this.proc !== proc) return;
      log.warn(`[mpv] exited code=${code} signal=${sig}`);
      this.#teardownSocket();
      this.proc = null;
      this.ready = false;
      this.emit('exit');
      if (!this.closing) this.#scheduleRespawn();
    });
    try {
      await this.#connect(proc);
      if (this.starts > 1) {
        this.restartDelay = 500;
        this.emit('restarted');
      }
    } catch (e) {
      log.error('[mpv] IPC connect failed:', e.message);
      try { proc.kill('SIGKILL'); } catch { /* ignore */ }
      // exit handler schedules respawn
    }
  }

  #scheduleRespawn() {
    const d = this.restartDelay;
    this.restartDelay = Math.min(this.restartDelay * 2, 10000);
    log.info(`[mpv] respawning in ${d}ms`);
    setTimeout(async () => {
      if (this.closing) return;
      await this.#spawn();
    }, d);
  }

  #connect(proc) {
    return new Promise((resolve, reject) => {
      const deadline = Date.now() + 10000;
      const attempt = () => {
        if (this.proc !== proc) return reject(new Error('mpv exited before IPC was ready'));
        const s = net.connect(this.sockPath);
        s.once('connect', () => {
          this.sock = s;
          let buf = '';
          s.on('data', (d) => {
            buf += d;
            let i;
            while ((i = buf.indexOf('\n')) >= 0) {
              const line = buf.slice(0, i);
              buf = buf.slice(i + 1);
              if (line) this.#onLine(line);
            }
          });
          s.on('error', () => { /* close follows */ });
          s.on('close', () => {
            if (this.sock === s) this.#teardownSocket();
          });
          this.ready = true;
          OBSERVED.forEach((p, n) => this.#send(['observe_property', n + 1, p]).catch(() => {}));
          resolve();
        });
        s.once('error', () => {
          s.destroy();
          if (Date.now() > deadline) return reject(new Error('timeout'));
          setTimeout(attempt, 100);
        });
      };
      attempt();
    });
  }

  #teardownSocket() {
    if (this.sock) { try { this.sock.destroy(); } catch { /* ignore */ } this.sock = null; }
    for (const { reject } of this.pending.values()) reject(new Error('mpv connection closed'));
    this.pending.clear();
  }

  #onLine(line) {
    let m;
    try { m = JSON.parse(line); } catch { return; }
    if (m.request_id !== undefined && this.pending.has(m.request_id)) {
      const { resolve, reject } = this.pending.get(m.request_id);
      this.pending.delete(m.request_id);
      return m.error === 'success' ? resolve(m.data) : reject(new Error(`mpv: ${m.error}`));
    }
    switch (m.event) {
      case 'property-change':
        this.props[m.name] = m.data;
        this.emit('prop', m.name, m.data);
        break;
      case 'file-loaded': this.emit('file-loaded'); break;
      case 'end-file': this.emit('end-file', { reason: m.reason, error: m.file_error }); break;
      default: break;
    }
  }

  #send(command) {
    return new Promise((resolve, reject) => {
      if (!this.sock) return reject(new Error('mpv not connected'));
      const id = ++this.reqId;
      const t = setTimeout(() => { this.pending.delete(id); reject(new Error('mpv command timeout')); }, 10000);
      this.pending.set(id, {
        resolve: (v) => { clearTimeout(t); resolve(v); },
        reject: (e) => { clearTimeout(t); reject(e); },
      });
      this.sock.write(JSON.stringify({ command, request_id: id }) + '\n');
    });
  }

  command(...args) { return this.#send(args); }
  get(name) { return this.#send(['get_property', name]); }
  set(name, value) { return this.#send(['set_property', name, value]); }

  async stop() { await this.command('stop'); }

  async shutdown() {
    this.closing = true;
    const p = this.proc;
    try { await this.command('quit'); } catch { /* ignore */ }
    if (p) {
      await new Promise((r) => {
        const t = setTimeout(() => { try { p.kill('SIGKILL'); } catch { /* ignore */ } r(); }, 2000);
        p.once('exit', () => { clearTimeout(t); r(); });
      });
    }
    this.#teardownSocket();
  }
}
