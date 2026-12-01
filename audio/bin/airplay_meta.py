#!/usr/bin/python3
"""shairport-sync metadata pipe -> nowplaying-airplay.json + art-airplay.jpg.

Stdlib only. The pipe carries a stream of
  <item><type>HEX8</type><code>HEX8</code><length>N</length>
  <data encoding="base64">...</data></item>
items (type/code are ASCII fourcc codes in hex). We only need:
  ssnc pbeg/prsm = playing, paus = paused, pend = stopped,
  ssnc mdst/mden = metadata bundle start/end, ssnc PICT = cover art,
  core minm/asar/asal = title/artist/album.
"""
import base64
import binascii
import os
import re
import signal
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import np_common  # noqa: E402

SOURCE = "airplay"
MAX_ITEM = 16 * 1024 * 1024  # artwork is base64 inside one item; cap runaway garbage
START = b"<item>"
END = b"</item>"
ITEM_RE = re.compile(
    rb"^<item>\s*<type>([0-9a-fA-F]{8})</type>\s*<code>([0-9a-fA-F]{8})</code>"
    rb"\s*<length>(\d+)</length>\s*(?:<data[^>]*>(.*?)</data>\s*)?</item>$",
    re.S,
)


def fourcc(hex8):
    try:
        s = binascii.unhexlify(hex8).decode("ascii")
    except (binascii.Error, UnicodeDecodeError):
        return None
    return s


class ItemParser:
    """Incremental, resynchronising parser. feed(bytes) -> list of
    (type, code, payload_bytes). Malformed items are dropped silently."""

    def __init__(self):
        self.buf = b""
        self.dropped = 0

    def feed(self, chunk):
        self.buf += chunk
        out = []
        while True:
            i = self.buf.find(START)
            if i < 0:
                # keep a possible partial "<item" prefix at the tail
                self.buf = self.buf[-(len(START) - 1):]
                break
            if i:
                self.buf = self.buf[i:]
            j = self.buf.find(END)
            if j < 0:
                if len(self.buf) > MAX_ITEM:
                    self.buf = self.buf[len(START):]  # resync
                    self.dropped += 1
                    continue
                break
            raw = self.buf[: j + len(END)]
            nxt = raw.find(START, len(START))
            if nxt >= 0:
                # a new item began before this one ended: truncated/corrupt
                self.buf = self.buf[nxt:]
                self.dropped += 1
                continue
            self.buf = self.buf[j + len(END):]
            item = self._parse(raw)
            if item is None:
                self.dropped += 1
            else:
                out.append(item)
        return out

    @staticmethod
    def _parse(raw):
        m = ITEM_RE.match(raw)
        if not m:
            return None
        t, c = fourcc(m.group(1)), fourcc(m.group(2))
        if t is None or c is None:
            return None
        data = b""
        if m.group(4) is not None:
            try:
                data = base64.b64decode(b"".join(m.group(4).split()), validate=True)
            except (binascii.Error, ValueError):
                return None
        return (t, c, data)


class AirplayState:
    def __init__(self, directory=None, clock=time.time):
        self.dir = directory or np_common.np_dir()
        self.clock = clock
        self.art_path = os.path.join(self.dir, "art-airplay.jpg")
        self.state = "stopped"
        self.reset_meta()
        self.in_bundle = False
        self.bundle = 0
        self.art_bundle = -1
        self.last_written = None
        self.dirty = False

    def reset_meta(self):
        self.title = self.artist = self.album = ""
        self.have_art = False

    def clear_art(self):
        np_common.remove_quiet(self.art_path)
        self.have_art = False

    @staticmethod
    def _text(b):
        return b.decode("utf-8", "replace").strip("\x00").strip()

    def handle(self, item):
        t, c, data = item
        if t == "ssnc":
            if c == "pbeg":
                self.reset_meta()
                self.clear_art()
                self.state = "playing"
                self.flush(force=True)
            elif c == "prsm":
                self.state = "playing"
                self.flush(force=True)
            elif c == "paus":
                self.state = "paused"
                self.flush(force=True)
            elif c == "pend":
                self.state = "stopped"
                self.reset_meta()
                self.clear_art()
                self.flush(force=True)
            elif c == "mdst":
                self.in_bundle = True
                self.bundle += 1
            elif c == "mden":
                self.in_bundle = False
                # new track with no artwork delivered in this bundle: drop stale art
                if self.have_art and self.art_bundle < self.bundle and self.title_changed:
                    self.clear_art()
                self.title_changed = False
                self.flush()
            elif c == "PICT":
                if data:
                    np_common.atomic_write(self.art_path, data)
                    self.have_art = True
                    self.art_bundle = self.bundle
                else:
                    self.clear_art()
                self.mark()
        elif t == "core":
            if c == "minm":
                new = self._text(data)
                if new != self.title:
                    self.title_changed = True
                self.title = new
                self.mark()
            elif c == "asar":
                self.artist = self._text(data)
                self.mark()
            elif c == "asal":
                self.album = self._text(data)
                self.mark()

    title_changed = False

    def mark(self):
        self.dirty = True
        if not self.in_bundle:
            self.flush()

    def snapshot(self):
        return (self.state, self.title, self.artist, self.album,
                self.art_path if self.have_art else "")

    def flush(self, force=False):
        snap = self.snapshot()
        if not force and not self.dirty and snap == self.last_written:
            return
        self.dirty = False
        if snap == self.last_written and not force:
            return
        state, title, artist, album, art = snap
        np_common.write_nowplaying(SOURCE, state, title, artist, album, art,
                                   updated=self.clock(), directory=self.dir)
        self.last_written = snap

    def stopped(self):
        """Pipe closed (shairport died/restarted)."""
        self.state = "stopped"
        self.reset_meta()
        self.clear_art()
        self.in_bundle = False
        self.flush(force=True)


def run(pipe_path, directory=None):
    np_common.ensure_dir(directory)
    st = AirplayState(directory)
    st.flush(force=True)  # publish initial "stopped"
    while True:
        parser = ItemParser()
        # Opening a FIFO read-only blocks until shairport opens the write end.
        # Wait for the FIFO to exist first (shairport creates it).
        while not os.path.exists(pipe_path):
            time.sleep(1)
        try:
            fd = os.open(pipe_path, os.O_RDONLY)
        except OSError:
            time.sleep(1)
            continue
        try:
            with os.fdopen(fd, "rb", buffering=0) as f:
                while True:
                    chunk = f.read(65536)
                    if not chunk:
                        break  # writer closed
                    for item in parser.feed(chunk):
                        try:
                            st.handle(item)
                        except Exception as e:  # never die on one bad item
                            print("airplay-meta: item error: %r" % (e,), file=sys.stderr)
        except OSError as e:
            print("airplay-meta: read error: %r" % (e,), file=sys.stderr)
        st.stopped()
        time.sleep(1)


def main():
    signal.signal(signal.SIGTERM, lambda *a: sys.exit(0))
    pipe = os.environ.get("SHAIRPORT_PIPE") or os.path.join(
        np_common.np_dir(), "shairport-sync-metadata")
    run(pipe)


if __name__ == "__main__":
    main()
