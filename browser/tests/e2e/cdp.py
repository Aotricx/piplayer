#!/usr/bin/python3
"""Tiny Chrome DevTools Protocol client for the e2e (needs python3-websockets).
  cdp.py eval  <url-substring> <js>        evaluate in the first page whose URL contains it; print the JSON result
  cdp.py sw    <js>                          evaluate in the extension's service worker (the "chrome-extension://" target)
  cdp.py click <url-substring> <js-rect>   js returns [x, y] (CSS px, viewport); dispatch a real mouse click there
Targets come from the --remote-debugging-port=9222 endpoint of the browser under test."""
import json
import sys
import urllib.request

from websockets.sync.client import connect


def targets():
    return json.load(urllib.request.urlopen("http://127.0.0.1:9222/json", timeout=5))


class Session:
    def __init__(self, sub):
        t = next((t for t in targets() if sub in t["url"] and t["type"] in ("page", "service_worker")), None)
        if not t:
            raise SystemExit("no target matching %r" % sub)
        self.ws = connect(t["webSocketDebuggerUrl"], max_size=None)
        self.n = 0

    def call(self, method, **params):
        self.n += 1
        self.ws.send(json.dumps({"id": self.n, "method": method, "params": params}))
        while True:
            m = json.loads(self.ws.recv(timeout=15))
            if m.get("id") == self.n:
                if "error" in m:
                    raise SystemExit("CDP error: %s" % m["error"])
                return m["result"]

    def eval(self, js):
        r = self.call("Runtime.evaluate", expression=js, returnByValue=True, awaitPromise=True, userGesture=True)
        if "exceptionDetails" in r:
            raise SystemExit("JS error: %s" % json.dumps(r["exceptionDetails"])[:300])
        return r["result"].get("value")


if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "sw":
        sub, js, cmd = "chrome-extension://", sys.argv[2], "eval"
    else:
        sub, js = sys.argv[2:4]
    s = Session(sub)
    if cmd == "eval":
        print(json.dumps(s.eval(js)))
    elif cmd == "click":
        x, y = s.eval(js)
        for typ in ("mouseMoved", "mousePressed", "mouseReleased"):
            s.call("Input.dispatchMouseEvent", type=typ, x=x, y=y, button="left", buttons=1 if typ == "mousePressed" else 0, clickCount=1)
        print(json.dumps([x, y]))
