// Persistent DataStore for yt-cast-receiver: one JSON file, atomic writes.
// Holds app.pid (stable DIAL identity) and mdxContext (screenId/deviceId) so phones that
// were linked keep working across reboots. Default node-persist store writes to CWD, which
// is not what we want on an appliance.
import fs from 'node:fs';
import path from 'node:path';
import { DataStore } from 'yt-cast-receiver';

export class JsonDataStore extends DataStore {
  #file;
  #data = {};
  #chain = Promise.resolve();

  constructor(dir) {
    super();
    fs.mkdirSync(dir, { recursive: true });
    this.#file = path.join(dir, 'receiver.json');
    try {
      this.#data = JSON.parse(fs.readFileSync(this.#file, 'utf8')) || {};
    } catch (e) {
      if (e.code !== 'ENOENT') {
        // Corrupt file: keep a copy, start fresh rather than crash-loop.
        try { fs.renameSync(this.#file, this.#file + '.corrupt'); } catch { /* ignore */ }
      }
      this.#data = {};
    }
  }

  async set(key, value) {
    this.#data[key] = value;
    this.#chain = this.#chain.then(() => this.#flush()).catch((e) => {
      this.logger.error('[piplayer] datastore write failed:', e);
    });
    await this.#chain;
  }

  async get(key) {
    const v = this.#data[key];
    return v === undefined ? null : v;
  }

  async clear() {
    this.#data = {};
    await this.#flush();
  }

  async #flush() {
    const tmp = this.#file + '.tmp';
    await fs.promises.writeFile(tmp, JSON.stringify(this.#data, null, 2), { mode: 0o600 });
    await fs.promises.rename(tmp, this.#file);
  }
}
