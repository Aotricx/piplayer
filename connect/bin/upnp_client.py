"""Minimal local UPnP AVTransport client for the gmediarender instance (stdlib only)."""
import re
import subprocess
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

AVT = "urn:schemas-upnp-org:service:AVTransport:1"
MAX_XML = 256 * 1024


def safe_xml(data):
    """Parse untrusted XML: refuse DTDs/entities (no expansion bombs), cap the size."""
    if isinstance(data, str):
        data = data.encode("utf-8", "replace")
    if len(data) > MAX_XML or re.search(rb"<!(DOCTYPE|ENTITY)", data, re.I):
        raise ValueError("xml rejected")
    return ET.fromstring(data)


def _http(url, data=None, headers=None, timeout=3):
    req = urllib.request.Request(url, data=data, headers=headers or {})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read(MAX_XML + 1)


def read_uuid(path):
    try:
        with open(path) as f:
            return f.read().strip().lower()
    except OSError:
        return ""


def local_hosts():
    """Addresses gmediarender may be listening on. libupnp binds to the *interface* address
    (not loopback), so ask the kernel for our global IPv4 addresses."""
    hosts = []
    try:
        out = subprocess.run(["ip", "-4", "-o", "addr", "show", "scope", "global"],
                             capture_output=True, text=True, timeout=3).stdout
        hosts = re.findall(r"\binet (\d+\.\d+\.\d+\.\d+)/", out)
    except Exception:
        pass
    return hosts + ["127.0.0.1"]


def find_control_url(uuid, base_port, scan=16, hosts=None, timeout=1.0):
    """Locate our gmediarender (libupnp may bump the port) and return its AVTransport
    control URL, or None. Matches on the persistent UDN."""
    for host in (hosts or local_hosts()):
        for port in range(base_port, base_port + scan):
            root = "http://%s:%d" % (host, port)
            try:
                tree = safe_xml(_http(root + "/description.xml", timeout=timeout))
            except Exception:
                continue
            ns = {"d": "urn:schemas-upnp-org:device-1-0"}
            udn = (tree.findtext(".//d:device/d:UDN", default="", namespaces=ns) or "").strip().lower()
            if uuid and udn != "uuid:" + uuid:
                continue
            for svc in tree.iterfind(".//d:service", ns):
                if (svc.findtext("d:serviceType", default="", namespaces=ns) or "").strip() == AVT:
                    ctl = (svc.findtext("d:controlURL", default="", namespaces=ns) or "").strip()
                    if ctl:
                        return urllib.parse.urljoin(root + "/", ctl)
    return None


def _esc(v):
    return str(v).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def soap(control_url, action, args=None, timeout=3):
    """Call an AVTransport action; returns {arg: text} of the response."""
    args = {"InstanceID": "0"} if args is None else args
    body = "".join("<%s>%s</%s>" % (k, _esc(v), k) for k, v in args.items())
    env = ('<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
           's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>'
           '<u:%s xmlns:u="%s">%s</u:%s></s:Body></s:Envelope>' % (action, AVT, body, action))
    raw = _http(control_url, env.encode(), {
        "Content-Type": 'text/xml; charset="utf-8"',
        "SOAPAction": '"%s#%s"' % (AVT, action)}, timeout)
    out = {}
    for el in safe_xml(raw).iter():
        if el.tag.endswith("Response"):
            for c in el:
                out[c.tag.split("}")[-1]] = c.text or ""
    return out


def parse_didl(didl):
    """DIDL-Lite -> {title, artist, album, art}. Never raises; garbage -> empty strings."""
    out = {"title": "", "artist": "", "album": "", "art": ""}
    if not isinstance(didl, str) or not didl.strip():
        return out
    try:
        root = safe_xml(didl)
    except Exception:
        return out

    def values(tag):
        seen = []
        for el in root.iter():
            t = (el.text or "").strip()
            if el.tag.split("}")[-1] == tag and t and t not in seen:
                seen.append(t)
        return seen

    out["title"] = (values("title") or [""])[0]
    out["artist"] = ", ".join(values("artist")[:4]) or (values("creator") or [""])[0]
    out["album"] = (values("album") or [""])[0]
    out["art"] = (values("albumArtURI") or [""])[0]
    return out
