// Tiny timestamp-less logger (journald adds timestamps). Satisfies yt-cast-receiver's Logger.
const ORDER = { debug: 0, info: 1, warn: 2, error: 3, none: 9 };

function fmt(a) {
  if (a instanceof Error) return a.stack || a.message;
  if (typeof a === 'string') return a;
  try { return JSON.stringify(a); } catch { return String(a); }
}

export class Logger {
  constructor(level = process.env.PIPLAYER_CAST_LOG || 'info') {
    this.level = level;
  }
  setLevel(l) { this.level = l; }
  #out(lvl, args) {
    if (ORDER[lvl] < (ORDER[this.level] ?? 1)) return;
    const line = `[${lvl}] ${args.map(fmt).join(' ')}\n`;
    (lvl === 'error' || lvl === 'warn' ? process.stderr : process.stdout).write(line);
  }
  error(...a) { this.#out('error', a); }
  warn(...a) { this.#out('warn', a); }
  info(...a) { this.#out('info', a); }
  debug(...a) { this.#out('debug', a); }
}
export const log = new Logger();
