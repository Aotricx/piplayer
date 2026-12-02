"""Shared helpers for the PiPlayer connect writers (stdlib only).

Same contract and atomic-write style as audio/bin/np_common.py:
  $XDG_RUNTIME_DIR/piplayer/nowplaying-<source>.json, art-<source>.jpg
plus an optional availability marker  up-<source>.json  that exists only while the
receiver is reachable (handy for "is Spotify / UPnP actually up?" checks).
"""
import json
import os
import tempfile
import threading
import time
import urllib.parse
import urllib.request

STATES = ("playing", "paused", "stopped")
MAX_ART_BYTES = 4 * 1024 * 1024


def np_dir():
    d = os.environ.get("PIPLAYER_NP_DIR")
    if d:
        return d
    xdg = os.environ.get("XDG_RUNTIME_DIR") or "/run/user/%d" % os.getuid()
    return os.path.join(xdg, "piplayer")


def ensure_dir(d=None):
    d = d or np_dir()
    os.makedirs(d, mode=0o755, exist_ok=True)
    try:
        os.chmod(d, 0o755)
    except OSError:
        pass
    return d


def atomic_write(path, data, mode=0o644):
    """tmp file in the same dir (dot-prefixed, never matches nowplaying-*/art-*) + rename."""
    d = os.path.dirname(path) or "."
    os.makedirs(d, mode=0o755, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", dir=d)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def text(v, limit=500):
    """Coerce an untrusted value to a clean single-line-ish string."""
    if not isinstance(v, str):
        return ""
    v = "".join(c for c in v if c == "\n" or c == "\t" or ord(c) >= 32).strip()
    return v[:limit]


def build_doc(source, state, title="", artist="", album="", art="", updated=None):
    if state not in STATES:
        raise ValueError("bad state %r" % (state,))
    return {
        "source": source, "state": state,
        "title": title or "", "artist": artist or "", "album": album or "",
        "art": art or "",
        "updated": float(time.time() if updated is None else updated),
    }


def write_nowplaying(source, state, title="", artist="", album="", art="",
                     updated=None, directory=None):
    d = ensure_dir(directory)
    doc = build_doc(source, state, title, artist, album, art, updated)
    path = os.path.join(d, "nowplaying-%s.json" % source)
    atomic_write(path, (json.dumps(doc, ensure_ascii=False) + "\n").encode("utf-8"))
    return path, doc


def set_up(source, name, up, directory=None):
    """Create/remove the availability marker up-<source>.json."""
    d = ensure_dir(directory)
    path = os.path.join(d, "up-%s.json" % source)
    if up:
        doc = {"source": source, "name": name or "", "updated": time.time()}
        atomic_write(path, (json.dumps(doc, ensure_ascii=False) + "\n").encode("utf-8"))
    else:
        remove_quiet(path)


def remove_quiet(path):
    try:
        os.unlink(path)
    except OSError:
        pass


def image_ok(data):
    return data[:3] == b"\xff\xd8\xff" or data[:8] == b"\x89PNG\r\n\x1a\n"


def fetch_image(url, timeout=10):
    """Download a JPEG/PNG (http/https only, size-capped). Returns bytes or None."""
    try:
        p = urllib.parse.urlparse(url)
        if p.scheme not in ("http", "https") or not p.netloc:
            return None
        req = urllib.request.Request(url, headers={"User-Agent": "PiPlayer"})
        with urllib.request.urlopen(req, timeout=timeout) as r:
            data = r.read(MAX_ART_BYTES + 1)
        if not data or len(data) > MAX_ART_BYTES or not image_ok(data):
            return None
        return data
    except Exception:
        return None


class ArtSlot:
    """Holds the current cover URL for one source and downloads it in the background.

    `path` is the local file once available, else "". `on_change()` is called (from the
    worker thread) when the path changes. A newer set_url()/reset() invalidates older
    downloads; the file is only published while its URL is still the current one.
    """

    def __init__(self, source, directory, on_change, fetch=fetch_image, threaded=True):
        self.dir = directory
        self.file = os.path.join(directory, "art-%s.jpg" % source)
        self.on_change = on_change
        self.fetch = fetch
        self.threaded = threaded
        self.url = ""
        self.path = ""
        self.token = 0
        self.lock = threading.Lock()

    def set_url(self, url):
        """Returns True if `path` was cleared synchronously (caller should republish)."""
        url = url if isinstance(url, str) and url.startswith(("http://", "https://")) else ""
        with self.lock:
            if url == self.url:
                return False
            self.url = url
            self.token += 1
            token = self.token
            changed = bool(self.path)
            self.path = ""
            remove_quiet(self.file)
        if url:
            if self.threaded:
                threading.Thread(target=self._work, args=(url, token), daemon=True).start()
            else:
                self._work(url, token)
        return changed

    def _work(self, url, token):
        data = self.fetch(url)
        if not data:
            return
        with self.lock:
            if token != self.token:
                return
            try:
                atomic_write(self.file, data)
            except OSError:
                return
            self.path = self.file
        self.on_change()

    def reset(self):
        with self.lock:
            self.token += 1
            self.url = ""
            self.path = ""
            remove_quiet(self.file)
