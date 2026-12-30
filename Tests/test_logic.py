#!/usr/bin/env python3
"""Mirror tests for RMPlayer shell logic.

The build machine here is Linux without Xcode/swiftc, so this mirrors
RangeAndMime.swift + GameStore discovery rules in Python and exercises
them against a self-made MV/MZ-style stub (Tests/stub-pc/www), including
a tiny HTTP server that implements the same Range/MIME/traversal rules
as GameSchemeHandler. It validates the *rules*; Swift compilation itself
is verified by the GitHub Actions macOS build.
"""
import json
import os
import re
import sys
import threading
import urllib.request
import urllib.error
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import unquote, urlparse

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "stub-pc")
WWW = os.path.join(ROOT, "www")

# --- mirror of RangeAndMime.mimeType ---
MIME = {
    "html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8",
    "css": "text/css; charset=utf-8", "json": "application/json; charset=utf-8",
    "png": "image/png", "jpg": "image/jpeg", "webp": "image/webp",
    "ogg": "audio/ogg", "m4a": "audio/mp4", "mp3": "audio/mpeg",
    "wav": "audio/wav", "webm": "video/webm", "mp4": "video/mp4",
    "wasm": "application/wasm", "ttf": "font/ttf", "otf": "font/otf",
    "woff": "font/woff", "woff2": "font/woff2",
    "rpgmvp": "application/octet-stream", "rpgmvo": "application/octet-stream",
    "rpgmvm": "application/octet-stream", "png_": "application/octet-stream",
    "ogg_": "application/octet-stream",
}
def mime(ext): return MIME.get(ext.lower(), "application/octet-stream")

# --- mirror of RangeAndMime.parseRange ---
def parse_range(header, size):
    if not header: return ("full", None)
    h = header.strip()
    if not h.lower().startswith("bytes="): return ("full", None)
    spec = h[6:].split(",")[0]
    parts = spec.split("-")
    if len(parts) != 2: return ("full", None)
    s, e = parts[0].strip(), parts[1].strip()
    if size <= 0: return ("unsatisfiable", None)
    if s == "":
        try: suffix = int(e)
        except ValueError: return ("unsatisfiable", None)
        if suffix <= 0: return ("unsatisfiable", None)
        return ("partial", (max(0, size - suffix), size - 1))
    try: start = int(s)
    except ValueError: return ("full", None)
    if start >= size: return ("unsatisfiable", None)
    end = size - 1
    if e:
        try: pe = int(e)
        except ValueError: return ("unsatisfiable", None)
        if pe < start: return ("unsatisfiable", None)
        end = min(pe, size - 1)
    return ("partial", (start, end))

# --- mirror of safeComponents + case-insensitive resolve ---
def safe_components(path):
    out = []
    for part in path.split("/"):
        if part in ("", "."): continue
        if part == ".." or "\0" in part: return None
        out.append(part)
    return out

def resolve(parts, root):
    cur = root
    for part in parts:
        exact = os.path.join(cur, part)
        if os.path.exists(exact):
            cur = exact; continue
        try: children = os.listdir(cur)
        except OSError: return None
        match = next((c for c in children if c.lower() == part.lower()), None)
        if match is None: return None
        cur = os.path.join(cur, match)
    return cur

# --- mirror of discovery (fast path + candidate scoring essentials) ---
def referenced_scripts(index_path):
    html = open(index_path, encoding="utf-8", errors="ignore").read()
    return [os.path.basename(m) for m in re.findall(r"""src\s*=\s*["']([^"']+\.js)["']""", html, re.I)]

def discover(picked):
    cands = []
    def consider(d, rel):
        idx = os.path.join(d, "index.html")
        if not os.path.isfile(idx): return
        present = sum(1 for n in ("js", "data", "img") if os.path.isdir(os.path.join(d, n)))
        if present == 0: return
        scripts = referenced_scripts(idx)
        engine = "MZ" if any("rmmz_" in s for s in scripts) else \
                 "MV" if any("rpg_" in s for s in scripts) else "未知"
        score = present * 20 + (40 if os.path.basename(d).lower() == "www" else 0) \
            + (20 if engine != "未知" else 0)
        cands.append({"root": d, "rel": rel, "engine": engine, "scripts": scripts, "score": score})
    consider(picked, "")
    for name in ("www", "WWW"):
        d = os.path.join(picked, name)
        if os.path.isdir(d): consider(d, name)
    return sorted(cands, key=lambda c: -c["score"])

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        path = unquote(urlparse(self.path).path)
        comps = safe_components(path)
        if comps is None: return self.send_body(403, b"forbidden")
        if not comps: comps = ["index.html"]
        f = resolve(comps, WWW)
        if f is None: return self.send_body(404, b"not found")
        if os.path.isdir(f):
            f = resolve(comps + ["index.html"], WWW)
            if f is None: return self.send_body(404, b"not found")
        data = open(f, "rb").read()
        size = len(data)
        kind, rng = parse_range(self.headers.get("Range"), size)
        ext = f.rsplit(".", 1)[-1] if "." in os.path.basename(f) else ""
        if kind == "unsatisfiable":
            self.send_response(416)
            self.send_header("Content-Range", f"bytes */{size}")
            self.send_header("Content-Length", "0"); self.end_headers(); return
        if kind == "partial":
            s, e = rng
            self.send_response(206)
            self.send_header("Content-Type", mime(ext))
            self.send_header("Content-Range", f"bytes {s}-{e}/{size}")
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(e - s + 1)); self.end_headers()
            self.wfile.write(data[s:e + 1]); return
        self.send_response(200)
        self.send_header("Content-Type", mime(ext))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(size)); self.end_headers()
        self.wfile.write(data)
    def send_body(self, code, body):
        self.send_response(code); self.send_header("Content-Length", str(len(body)))
        self.end_headers(); self.wfile.write(body)

def fetch(port, path, headers=None):
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", headers=headers or {})
    try:
        with urllib.request.urlopen(req) as r:
            return r.status, dict(r.headers), r.read()
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), e.read()

def main():
    fails = []
    def check(name, cond):
        print(("PASS " if cond else "FAIL ") + name)
        if not cond: fails.append(name)

    # stub media payloads (deterministic bytes, not real media)
    with open(os.path.join(WWW, "movies", "test.mp4"), "wb") as f: f.write(bytes(range(256)) * 40)
    with open(os.path.join(WWW, "audio", "test.m4a"), "wb") as f: f.write(b"\x00" * 5000)
    with open(os.path.join(WWW, "js", "effekseer.wasm"), "wb") as f: f.write(b"\x00asm" + b"\x00" * 100)
    with open(os.path.join(WWW, "img", "pic.rpgmvp"), "wb") as f: f.write(b"RPGMV" + b"\x00" * 50)

    # discovery: pick outermost PC folder only
    cands = discover(ROOT)
    check("discovery finds exactly one candidate", len(cands) == 1)
    check("candidate is www", cands and cands[0]["rel"] == "www")
    check("engine detected MZ", cands and cands[0]["engine"] == "MZ")
    check("core script listed", cands and "rmmz_core.js" in cands[0]["scripts"])

    # range parsing unit checks
    check("range full", parse_range(None, 100) == ("full", None))
    check("range start-end", parse_range("bytes=10-19", 100) == ("partial", (10, 19)))
    check("range open end", parse_range("bytes=90-", 100) == ("partial", (90, 99)))
    check("range suffix", parse_range("bytes=-10", 100) == ("partial", (90, 99)))
    check("range clamp", parse_range("bytes=90-9999", 100) == ("partial", (90, 99)))
    check("range unsatisfiable", parse_range("bytes=100-", 100)[0] == "unsatisfiable")
    check("traversal rejected", safe_components("/../etc/passwd") is None)
    check("wasm mime", mime("wasm") == "application/wasm")
    check("encrypted mime", mime("rpgmvp") == "application/octet-stream")

    server = HTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    threading.Thread(target=server.serve_forever, daemon=True).start()

    st, hd, body = fetch(port, "/index.html")
    check("index 200 html", st == 200 and "text/html" in hd.get("Content-Type", ""))
    st, hd, body = fetch(port, "/data/System.json")
    check("XHR json 200", st == 200 and json.loads(body)["gameTitle"] == "Stub Game")
    st, hd, body = fetch(port, "/DATA/system.JSON")
    check("case-insensitive path", st == 200)
    st, hd, body = fetch(port, "/js/effekseer.wasm")
    check("wasm served application/wasm", st == 200 and hd.get("Content-Type") == "application/wasm")
    st, hd, body = fetch(port, "/movies/test.mp4", {"Range": "bytes=1000-1999"})
    check("video range 206", st == 206 and len(body) == 1000
          and hd.get("Content-Range", "").startswith("bytes 1000-1999/"))
    st, hd, body = fetch(port, "/audio/test.m4a", {"Range": "bytes=-500"})
    check("audio suffix range", st == 206 and len(body) == 500)
    st, hd, body = fetch(port, "/movies/test.mp4", {"Range": "bytes=999999-"})
    check("range 416", st == 416)
    st, hd, body = fetch(port, "/../stub-pc/www/data/System.json")
    check("traversal blocked", st in (403, 404))
    st, hd, body = fetch(port, "/img/pic.rpgmvp")
    check("encrypted asset octet-stream", st == 200
          and hd.get("Content-Type") == "application/octet-stream")
    server.shutdown()

    # --- bootstrap JS (FPS overlay + low-res DPR clamp) run under node ---
    # Extract the JS template from GameViewController.swift so the test
    # exercises the exact string the shell injects.
    swift_path = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                              "..", "RMPlayer", "GameViewController.swift")
    swift = open(swift_path, encoding="utf-8").read()
    m = re.search(r'func bootstrapJS\(fps: Bool, lowRes: Bool\) -> String \{\s*"""(.*?)"""',
                  swift, re.S)
    check("bootstrapJS template found", m is not None)
    check("fps/lowRes persisted keys", '"fpsEnabled"' in swift
          and '"lowResEnabled"' in swift)
    check("low-res toggle reloads", "confirmToggleLowRes" in swift
          and "webView.reload()" in swift)
    if m:
        template = m.group(1)
        harness = r'''
const fs = require('fs');
const template = fs.readFileSync(process.argv[2], 'utf8');
function run(fps, lowRes, withGraphics) {
  const js = template
    .replace('\\(fps ? "true" : "false")', String(fps))
    .replace('\\(lowRes ? "true" : "false")', String(lowRes));
  const listeners = {}, intervals = [];
  let rafCb = null, now = 0;
  const body = { children: [], appendChild(el) { el.parentNode = this; this.children.push(el); },
                 removeChild(el) { this.children = this.children.filter(c => c !== el); } };
  global.window = globalThis;
  Object.defineProperty(globalThis, 'devicePixelRatio',
    { value: 3, configurable: true, writable: true });
  global.document = {
    body: null, documentElement: body, head: body,
    querySelector: () => null,
    createElement: () => ({ style: {}, textContent: '', parentNode: null }),
    addEventListener: (t, f) => { (listeners[t] = listeners[t] || []).push(f); },
    dispatchEvent: () => true,
  };
  global.performance = { now: () => now };
  global.requestAnimationFrame = cb => { rafCb = cb; return 1; };
  global.cancelAnimationFrame = () => { rafCb = null; };
  global.setInterval = (f) => { intervals.push(f); return intervals.length; };
  global.clearInterval = () => {};
  global.KeyboardEvent = class {};
  if (withGraphics) {
    global.Graphics = { width: 816, height: 624,
      _renderer: { resolution: 2, resized: null,
                   resize(w, h) { this.resized = [w, h]; } } };
  } else { delete global.Graphics; }
  delete global.__rmSetFps; delete global.SceneManager; delete global.WebAudio;
  eval(js);
  const out = { dpr: globalThis.devicePixelRatio };
  // fire DOMContentLoaded with body present
  global.document.body = body;
  (listeners['DOMContentLoaded'] || []).forEach(f => f());
  const fpsDivs = () => body.children.filter(
    c => c.style && c.style.cssText && c.style.cssText.includes('z-index'));
  out.divCount = fpsDivs().length;
  if (fpsDivs().length) {
    out.css = fpsDivs()[0].style.cssText;
    // simulate ~60fps for 600ms of rAF timestamps
    for (let t = 1000 / 60; t <= 600; t += 1000 / 60) {
      now = t; const cb = rafCb; rafCb = null; if (cb) cb(t);
    }
    out.fpsText = fpsDivs()[0].textContent;
    global.__rmSetFps(false);
    out.divCountAfterOff = fpsDivs().length;
  }
  intervals.forEach(f => { try { f(); } catch (e) {} });
  if (withGraphics) {
    out.rendererResolution = global.Graphics._renderer.resolution;
    out.rendererResized = global.Graphics._renderer.resized;
  }
  return out;
}
console.log(JSON.stringify({
  lowResOn: run(true, true, true),
  lowResOff: run(false, false, false),
}));
'''
        import subprocess, tempfile
        with tempfile.TemporaryDirectory() as td:
            tpl = os.path.join(td, "bootstrap.js")
            har = os.path.join(td, "harness.js")
            open(tpl, "w", encoding="utf-8").write(template)
            open(har, "w", encoding="utf-8").write(harness)
            proc = subprocess.run(["node", har, tpl],
                                  capture_output=True, text=True, timeout=30)
        check("bootstrap JS runs under node", proc.returncode == 0)
        if proc.returncode == 0:
            res = json.loads(proc.stdout.strip().splitlines()[-1])
            on, off = res["lowResOn"], res["lowResOff"]
            check("low-res clamps DPR to 1", on["dpr"] == 1)
            check("low-res off keeps DPR", off["dpr"] == 3)
            check("fps div shown by default-on", on["divCount"] == 1)
            check("fps div topmost + touch-through",
                  "z-index:2147483647" in on["css"]
                  and "pointer-events:none" in on["css"])
            check("fps counts ~60", on["fpsText"] in ("59 FPS", "60 FPS", "61 FPS"))
            check("fps toggle off removes div", on["divCountAfterOff"] == 0)
            check("fps off by default", off["divCount"] == 0)
            check("pixi renderer dropped to 1x + logical resize",
                  on["rendererResolution"] == 1
                  and on["rendererResized"] == [816, 624])

    print(f"\n{len(fails)} failures" if fails else "\nALL PASS")
    return 1 if fails else 0

if __name__ == "__main__":
    sys.exit(main())
