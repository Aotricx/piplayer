"""Shared helpers for PiPlayer now-playing writers (stdlib only).

Contract: /run/user/1000/piplayer/nowplaying-<source>.json, written atomically.
"""
import json
import os
import tempfile
import time

STATES = ("playing", "paused", "stopped")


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
    """Write bytes to path atomically (tmp file in the same dir + rename).

    The temp name starts with '.' and does not match nowplaying-*.json /
    art-*.jpg so a reader globbing the directory never sees a partial file.
    """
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


def build_doc(source, state, title="", artist="", album="", art="", updated=None):
    if state not in STATES:
        raise ValueError("bad state %r" % (state,))
    return {
        "source": source,
        "state": state,
        "title": title or "",
        "artist": artist or "",
        "album": album or "",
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


def remove_quiet(path):
    try:
        os.unlink(path)
    except OSError:
        pass
