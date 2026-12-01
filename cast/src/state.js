// Small persisted player state (volume/mute) so the Pi comes back at the last volume.
import fs from 'node:fs';
import path from 'node:path';

export class StateStore {
  constructor(dir) {
    this.file = path.join(dir, 'player.json');
    this.timer = null;
    fs.mkdirSync(dir, { recursive: true });
  }
  load() {
    try {
      const j = JSON.parse(fs.readFileSync(this.file, 'utf8'));
      return { volume: Math.max(0, Math.min(100, Number(j.volume))), muted: !!j.muted };
    } catch {
      return { volume: Number(process.env.PIPLAYER_CAST_VOLUME || 70), muted: false };
    }
  }
  save(volume, muted) {
    clearTimeout(this.timer);
    this.timer = setTimeout(() => {
      try {
        const tmp = this.file + '.tmp';
        fs.writeFileSync(tmp, JSON.stringify({ volume, muted }));
        fs.renameSync(tmp, this.file);
      } catch { /* best effort */ }
    }, 1000);
    this.timer.unref?.();
  }
}
