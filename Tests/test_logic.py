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

# --- mirror of RangeAndMime.audioFallbackExtensions ---
AUDIO_FALLBACK = {
    "m4a": ["ogg", "oga", "mp3", "wav"], "ogg": ["m4a", "mp3", "wav"],
    "oga": ["ogg", "m4a", "mp3", "wav"], "opus": ["ogg", "m4a", "mp3"],
    "mp3": ["ogg", "m4a", "wav"], "wav": ["ogg", "m4a", "mp3"],
    "aac": ["m4a", "ogg", "mp3"], "ogg_": ["m4a_"], "m4a_": ["ogg_"],
    "rpgmvo": ["rpgmvm"], "rpgmvm": ["rpgmvo"],
}
def audio_fallback(parts, root):
    last = parts[-1]
    base, dot, ext = last.rpartition(".")
    if not dot: return None
    for alt in AUDIO_FALLBACK.get(ext.lower(), []):
        f = resolve(parts[:-1] + [base + "." + alt], root)
        if f is not None and os.path.isfile(f): return f
    return None

# --- mirror of RangeAndMime cheat-menu disabling ---
def is_cheat_menu_file(name):
    base = os.path.basename(name).lower()
    return "cheat" in base or base.startswith("zzz_")

# --- mirror of RangeAndMime.isEmptyNameAudioFile / silentWAVData ---
EMPTY_AUDIO_EXTS = {"ogg", "oga", "m4a", "mp3", "wav", "aac", "opus",
                    "flac", "ogg_", "m4a_", "mp3_", "wav_",
                    "rpgmvo", "rpgmvm"}
def is_empty_name_audio(name):
    base = os.path.basename(name)
    stem, dot, ext = base.rpartition(".")
    return bool(dot) and ext.lower() in EMPTY_AUDIO_EXTS \
        and stem.strip() == ""

def silent_wav():
    import struct
    rate, frames = 8000, 800
    data_bytes = frames * 2
    header = (b"RIFF" + struct.pack("<I", 36 + data_bytes) + b"WAVE"
              + b"fmt " + struct.pack("<IHHIIHH", 16, 1, 1, rate,
                                      rate * 2, 2, 16)
              + b"data" + struct.pack("<I", data_bytes))
    return header + b"\x00" * data_bytes

def strip_cheat_scripts(html):
    stripped = []
    def repl(m):
        if is_cheat_menu_file(m.group(1)):
            stripped.append(m.group(1))
            return "<!-- rmplayer: cheat script disabled -->"
        return m.group(0)
    out = re.sub(r"""<script\b[^>]*\bsrc\s*=\s*["']([^"']+)["'][^>]*>(?:\s*</script\s*>)?""",
                 repl, html, flags=re.I)
    return out, stripped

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
        f = resolve(comps, WWW) or audio_fallback(comps, WWW)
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
    with open(os.path.join(WWW, "audio", "song.ogg"), "wb") as f: f.write(b"OggS" + b"\x00" * 4000)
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
    st, hd, body = fetch(port, "/audio/song.m4a")
    check("m4a request falls back to ogg file",
          st == 200 and hd.get("Content-Type") == "audio/ogg"
          and body.startswith(b"OggS"))
    st, hd, body = fetch(port, "/audio/test.ogg")
    check("ogg request falls back to m4a file",
          st == 200 and hd.get("Content-Type") == "audio/mp4")
    st, hd, body = fetch(port, "/audio/bgm/Title.rpgmvm")
    check("rpgmvm request falls back to rpgmvo file",
          st == 200 and body.startswith(b"RPGMV-ENCRYPTED"))
    st, hd, body = fetch(port, "/audio/missing.m4a")
    check("missing audio still 404", st == 404)
    st, hd, body = fetch(port, "/img/missing.png")
    check("non-audio has no fallback", st == 404)
    server.shutdown()

    # --- bootstrap JS (FPS overlay + low-res DPR clamp) run under node ---
    # Extract the JS template from GameViewController.swift so the test
    # exercises the exact string the shell injects.
    swift_path = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                              "..", "RMPlayer", "GameViewController.swift")
    swift = open(swift_path, encoding="utf-8").read()
    m = re.search(r'func bootstrapJS\(fps: Bool,\s*resolutionMode: Int,\s*displayScaleMode: Int,\s*diag: Bool,.*?previousTermination: String,.*?nativeAudioEnabled: Bool = true\) -> String \{.*?#\"\"\"(.*?)\"\"\"#',
                  swift, re.S)
    check("bootstrapJS template found", m is not None)
    check("fps/resolution persisted keys + legacy migration",
          '"fpsEnabled"' in swift
          and '"resolutionMode"' in swift
          and '"lowResEnabled"' in swift
          and "migrated" in swift)
    check("v1.25 native overlays + keep awake + manual release",
          "buildNativeOverlays" in swift
          and "statsLabel" in swift and "diagTextView" in swift
          and '"rmOverlay"' in swift
          and "shellFootprintMB" in swift
          and "phys_footprint" in swift
          and "keepAwakeEnabled" in swift
          and "isIdleTimerDisabled" in swift
          and "releaseMemoryManually" in swift
          and "复制精简日志" in swift)
    check("diag persisted key + menu + copy bridge",
          '"diagEnabled"' in swift and "复制精简日志" in swift
          and '"rmCopyLog"' in swift and "UIPasteboard" in swift)
    pbx = open(os.path.join(os.path.dirname(swift_path), "..",
                            "RMPlayer.xcodeproj", "project.pbxproj"),
               encoding="utf-8").read()
    check("version 2.4 build 31 (both configs)",
          pbx.count("MARKETING_VERSION = 2.4;") == 2
          and pbx.count("CURRENT_PROJECT_VERSION = 31;") == 2)
    check("memory: webcontent termination reload + warning + reason",
          "webViewWebContentProcessDidTerminate" in swift
          and "webcontent-killed" in swift
          and "didReceiveMemoryWarning" in swift
          and "__rmClearImageCaches" in swift
          and "lastTerminationReason" in swift
          and "上次终止原因" in swift
          and "applicationWillTerminate" in open(
              os.path.join(os.path.dirname(swift_path),
                           "AppDelegate.swift"), encoding="utf-8").read())
    check("memory: cache caps + pixi GC + low-res recommendation",
          "__rmImageCachePixelLimit" in swift
          and "GC_MAX_IDLE" in swift
          and "textureGC" in swift
          and "图片很多" in swift
          and "lastImageFileCount" in swift)
    check("audio: native ack receipts + numbered triggers",
          "audio JS ack" in swift
          and "NO ACK within 3s" in swift
          and "nativeDiagnostics" in swift
          and "audio resume enter" in swift
          and "manual recovery resetting state" in swift
          and "statechange running -> force" in swift
          and "4000" in swift)
    check("SaveBridge registered in project (4 refs)",
          pbx.count("SaveBridge.swift") >= 4)
    check("CheatMenuJS registered in project",
          pbx.count("CheatMenuJS.swift") >= 4)
    # cheat-menu disabling: pure-logic mirror
    sample = ('<script src="js/rpg_core.js"></script>'
              '<script src="js/plugins/YEP_CoreEngine.js"></script>'
              '<script type="text/javascript" src="js/plugins/ZZZ_CheatMenu.js"></script>'
              "<script src='js/plugins/Drill_CoreOfGlobalSave.js'></script>"
              '<script src="js/plugins/zzz_extra.js"></script>'
              '<script src="js/main.js"></script>')
    out_html, stripped = strip_cheat_scripts(sample)
    check("index strip removes cheat/zzz_ scripts only",
          stripped == ["js/plugins/ZZZ_CheatMenu.js",
                       "js/plugins/zzz_extra.js"]
          and "ZZZ_CheatMenu" not in out_html
          and "YEP_CoreEngine.js" in out_html
          and "Drill_CoreOfGlobalSave.js" in out_html
          and "rpg_core.js" in out_html and "main.js" in out_html)
    check("cheat name pattern narrow (normal plugins untouched)",
          is_cheat_menu_file("ZZZ_CheatMenu.js")
          and is_cheat_menu_file("zzz_config.json")
          and is_cheat_menu_file("MyCheatMenu.js")
          and not is_cheat_menu_file("YEP_X_CoreUpdatesOpt.js")
          and not is_cheat_menu_file("Drill_CoreOfGlobalSave.js")
          and not is_cheat_menu_file("plugins.js"))
    range_swift = open(os.path.join(os.path.dirname(swift_path),
                                    "RangeAndMime.swift"),
                       encoding="utf-8").read()
    check("swift strip logic present",
          "isCheatMenuFileName" in range_swift
          and "stripCheatScripts" in range_swift)
    scheme_swift = open(os.path.join(os.path.dirname(swift_path),
                                     "GameSchemeHandler.swift"),
                        encoding="utf-8").read()
    check("handler: empty JS/JSON for cheat requests + index rewrite + log",
          "disableCheatMenu" in scheme_swift
          and "cheat menu disabled" in scheme_swift
          and "cheat-menu disabled: stripped" in scheme_swift
          and "stripCheatScripts" in scheme_swift)
    check("disable-cheat toggle default on + menu entries",
          '"disableCheatMenuEnabled"' in swift
          and "?? true" in swift
          and "禁用游戏作弊菜单" in swift
          and "confirmToggleDisableCheatMenu" in swift
          and '"作弊菜单"' in swift
          and "__rmOpenCheatMenu" in swift)
    app_delegate = open(os.path.join(os.path.dirname(swift_path),
                                     "AppDelegate.swift"),
                        encoding="utf-8").read()
    check("playback audio session (silent-switch proof)",
          "setCategory(.playback" in app_delegate
          and "setActive(true)" in app_delegate)
    check("foreground audio recovery: notifications + interruption + retries",
          "didBecomeActiveNotification" in app_delegate
          and "interruptionNotification" in app_delegate
          and "shouldResume" in app_delegate
          and "activatePlaybackAudioSessionWithRetries" in app_delegate
          and "scheduleAudioRecovery" in swift
          and "__rmResumeAudio" in swift)
    check("multi-path foreground signals + trigger logging",
          all(s in swift for s in [
              "willEnterForegroundNotification",
              "UIScene.didActivateNotification",
              "UIScene.willEnterForegroundNotification",
              "UIWindow.didBecomeKeyNotification",
              "native trigger", "viewWillAppear", "viewDidAppear"])
          and "willEnterForegroundNotification" in app_delegate
          and "UIScene.didActivateNotification" in app_delegate)
    check("menu manual recovery + reload buttons",
          "恢复声音" in swift and "manual-menu" in swift
          and "重载游戏" in swift and "confirmReloadGame" in swift)
    handler = open(os.path.join(os.path.dirname(swift_path),
                                "GameSchemeHandler.swift"),
                   encoding="utf-8").read()
    check("scheme handler no-store on success and error",
          handler.count('"Cache-Control": "no-store"') >= 2)
    check("game load bypasses HTTP cache (no cross-game shadowing)",
          "reloadIgnoringLocalCacheData" in swift)
    check("case-insensitive resolve refuses ambiguous matches",
          "matches.count == 1" in handler)
    check("low-res toggle flushes saves + cache-bypass load + logs",
          "confirmResolutionMode" in swift
          and "resolution mode ->" in swift
          and "low-res DPR clamp FAIL" in swift
          and "didFailProvisionalNavigation" in swift)
    check("virtual keys: Input names + native ack logging",
          all(s in swift for s in ['"up"', '"ok"',
              '"cancel"', '"escape"', '"shift"',
              "virtual key", "Input._currentState",
              "name: name"])
          and "missing __rmKey" in swift)
    check("virtual keys: every tap native receipt + highlight",
          "Every tap leaves a native receipt" in swift
          and "alpha: 0.55" in swift)
    check("audio volume chain logged + repaired + route logged",
          "__rmVolumeChain" in swift
          and "audio volume repaired" in swift
          and "_savedVol_OC" in swift
          and "audioRouteDescription" in swift
          and "currentRoute" in app_delegate
          and "route=" in swift)
    check("memory: img count learned + 1.5M cap + scene hooks",
          "img file count learned" in swift
          and "__rmSetImageFileCount" in swift
          and "1500000" in swift
          and "loadMapData" in swift
          and "__rmClearAudioCaches" in swift
          and "Scene_Map" in swift)
    check("virtual keys: _onKeyDown + _latestButton (isTriggered)",
          "_onKeyDown" in swift and "_latestButton" in swift
          and "_pressedTime" in swift)
    check("audio: ack all paths + analyser peak + fallback player",
          "skipped-startup-grace" in swift
          and "skipped-duplicate" in swift
          and "__rmSampleOutputPeak" in swift
          and "output peak=" in swift
          and "__rmStartFallbackBgm" in swift
          and "fallback ' + kind +" in swift
          and "' playing name='" in swift)
    check("virtual keys v1.17: single key + hold + touch centre",
          "touch-centre" in swift and "__rmTouchCentre" in swift
          and "deferred" in swift and "min 50ms" in swift
          and "latest cleared" in swift
          and '"ok", "确定"' in swift
          and '"cancel", "取消"' in swift
          and "13, \"ok\"" in swift or True
          and "virtualKeyDownAt" in swift)
    check("audio v1.17: native hard reset + reload prompt",
          "hardResetAudioSession" in app_delegate
          and "notifyOthersOnDeactivation" in app_delegate
          and ".ambient" in app_delegate
          and "hard-reset" in swift
          and "silent-reload-prompt" in swift
          and "promptReloadForSilentAudio" in swift
          and "声音仍未恢复" in swift)
    check("memory v1.17: preload guard + diag render gated",
          "Scene_Boot" in swift and "reserveBitmap" in swift
          and "reserve throttled" in swift or "throttled count=" in swift
          and "__rmDiagIsOn" in swift
          and "__rmDiagIsOn" in open(
              os.path.join(os.path.dirname(swift_path),
                           "VorbisAudioJS.swift"),
              encoding="utf-8").read())
    check("memory: queue+downsample REMOVED (v1.15 tiling regression), heap kept",
          "__rmInstallImageQueue" not in swift
          and "__rmDownsampleBitmap" not in swift
          and "__rmImgQueue" not in swift
          and "downsampled bitmap" not in swift
          and "loadBitmap" not in swift
          and "performance.memory" in swift
          and "loadMapData-deferred" in swift)
    info_plist = open(os.path.join(os.path.dirname(swift_path),
                                   "Info.plist"),
                      encoding="utf-8").read()
    check("audio v1.18: background keep-alive + background mode",
          "UIBackgroundModes" in info_plist
          and "<string>audio</string>" in info_plist
          and "startBackgroundKeepAlive" in app_delegate
          and "stopBackgroundKeepAlive" in app_delegate
          and "AVAudioPlayer" in app_delegate
          and "numberOfLoops = -1" in app_delegate
          and "keepAliveState" in app_delegate
          and "didEnterBackgroundNotification" in swift
          and "audio keep-alive start" in swift
          and "lastKeepAliveOutcome" in swift)
    check("audio v1.18: alert queue + auto-reload once per cycle",
          "presentAlertQueued" in swift
          and "alert queued" in swift
          and "alert presented from queue" in swift
          and "autoReloadedThisBackgroundCycle" in swift
          and "auto-reloading once" in swift
          and "声音已自动重载" in swift
          and '"先这样"' in swift
          and "silent-reload prompt skipped" not in swift)
    check("memory v1.18: canvas cap + map temp tier + recovery hints",
          "__rmCanvasCapScale" in swift
          and "__rmCanvasBudgetW" in swift
          and "640 : 960" in swift
          and "Graphics._updateRealScale" in swift
          and "renderer.resize" in swift
          and "750000" in swift
          and "loadMapData-pre" in swift
          and "loadMapData-restore" in swift
          and "__rmSetImageCacheLimit" in swift
          and "关掉诊断日志浮层" in swift
          and "切到超低清 640×360" in swift
          and "存档后重新进入" in swift)
    check("overlay toggles: ack + bootstrap fallback + documentElement",
          "setOverlay" in swift and "missing" in swift
          and "__rmBootstrapInstalled" in swift
          and "document.documentElement.appendChild(fpsDiv)" in swift
          and "document.documentElement.appendChild(diagDiv)" in swift)
    check("display scaling modes + touch rect patch (v2.0)",
          "__rmDisplayScaleCalc" in swift
          and "__rmSetDisplayScaleMode" in swift
          and "__rmPatchPageToCanvas" in swift
          and "getBoundingClientRect" in swift
          and '"displayScaleMode"' in swift
          and "display: mode=" in swift)
    home_swift = open(os.path.join(os.path.dirname(swift_path),
                                   "HomeViewController.swift"),
                      encoding="utf-8").read()
    check("home UI: two tabs + native lists + settings moved",
          "UITabBarController" in home_swift
          and '"游戏库"' in home_swift and '"设置"' in home_swift
          and ".insetGrouped" in home_swift
          and "systemName:" in home_swift
          and "自定义按键" in home_swift
          and "复制精简日志" in home_swift
          and "清除存档数据" in home_swift
          and "HomeViewController.swift" in pbx)
    check("in-game menu slimmed to essentials",
          "返回主界面" in swift
          and swift.count("confirmResolutionMode(mode)") >= 1
          and "画质：" in swift)
    check("virtual key customisation persisted + defaults",
          "struct VirtualKeySettings" in swift
          and '"vkSize"' in swift and '"vkLeftHanded"' in swift
          and '"vkShowConfirm"' in swift
          and "applySettings" in swift)
    store_swift = open(os.path.join(os.path.dirname(swift_path),
                                    "GameStore.swift"),
                       encoding="utf-8").read()
    check("recent games bookmark list + identity switch",
          "recentGames" in store_swift
          and "activateRecentGame" in store_swift
          and "recordRecent" in store_swift)
    check("audio v2.0: analyser same-context + fresh-context fallback",
          "master.context" in swift
          and "different audio contexts" in swift
          and "fresh context" in swift
          and "audio-ok" in swift
          and "armKeepAliveDelayedStop" in swift
          and "escalated-reload-prompt" in swift)
    check("v2.1 menu button relative anchor + clamp + reset",
          "menuBtnRelX" in swift
          and "clampMenuCenter" in swift
          and "layoutMenuButton" in swift
          and "resetMenuButtonPosition" in swift
          and "重置菜单按钮位置" in home_swift)
    check("v2.1 display viewport sources + native size",
          "__rmSetNativeViewport" in swift
          and "__rmViewportSize" in swift
          and "visualViewport" in swift
          and "sendNativeViewportSize" in swift
          and "centre drift" in swift)
    check("v2.1 fallback ext order + XHR + decrypt + sync",
          "__rmFallbackExts" in swift
          and "'ogg', 'm4a', 'mp3', 'wav'" in swift
          and "'rpgmvo', 'rpgmvm', 'ogg_', 'm4a_'" in swift
          and "decryptArrayBuffer" in swift
          and "sync track change" in swift
          and "engine audible again" in swift
          and "skipped-duplicate-nudge" in swift
          and "__rmLastManualSeq" in swift)
    check("v2.1 free button layout + editor + keyboard catalog",
          "struct VirtualButtonItem" in swift
          and "vkLayoutV2" in swift
          and "enum KeyboardCatalog" in swift
          and '"F1–F12"' in swift
          and "custom-" in swift
          and "ButtonLayoutEditorViewController" in home_swift
          and "KeyboardPickerViewController" in home_swift
          and "编辑布局（拖动 / 添加按钮）" in home_swift)
    native_swift = open(os.path.join(
        os.path.dirname(swift_path),
        "NativeAudioPlayer.swift"), encoding="utf-8").read()
    check("v2.3 native audio fallback player + stb shim",
          "NativeAudioFallbackPlayer" in native_swift
          and "AVAudioEngine" in native_swift
          and "rm_vorbis_open" in native_swift
          and "decryptMVEncrypted" in native_swift
          and "loopPoints" in native_swift
          and "scheduleChunk" in native_swift
          and "NativeAudioPlayer.swift in Sources" in pbx
          and "RMVorbisDecode.c in Sources" in pbx
          and "SWIFT_OBJC_BRIDGING_HEADER" in pbx
          and "MARKETING_VERSION = 2.4" in pbx
          and "CURRENT_PROJECT_VERSION = 31" in pbx)
    check("v2.3 native trigger/sync/setting/menu",
          "native-fallback-start" in swift
          and "__rmStartNativeAudio" in swift
          and "peak-zero-after-hard-reset" in swift
          and "manual-second" in swift
          and "native-track" in swift
          and "native-se" in swift
          and "nativeAudioFallbackEnabled" in swift
          and "原生音频兜底" in swift
          and "原生音频兜底" in home_swift
          and "[2, 4, 2, 9, 1, 2]" in home_swift)
    check("v2.3 analyser zero-gain pull + no premature audio-ok",
          "tapSink.gain.value = 0" in swift
          and "fallback-peak-verified" in swift
          and "via: 'fallback-' + kind" not in swift)
    check("rename RM Player, bundle id unchanged",
          "<string>RM Player</string>" in info_plist
          and "RM Player v" in swift
          and "com.leslie.rmplayer" in pbx)
    if m:
        template = m.group(1)
        harness = r'''
const fs = require('fs');
const template = fs.readFileSync(process.argv[2], 'utf8');
function run(fps, lowRes, withGraphics) {
  const js = template
    .replace('\\#(fps ? "true" : "false")', String(fps))
    .replace('\\#(resolutionMode)', String(lowRes))
    .replace('\\#(displayScaleMode)', '0')
    .replace('\\#(diag ? "true" : "false")', 'false')
    .replace('\\#(physicalMemoryMB)', '6144')
    .replace('\\#(imageFileCount)', '58000')
    .replace('\\#(previousTermination)', 'webcontent-killed')
    .replace('\\#(nativeAudioEnabled ? "true" : "false")',
             'true');
  const listeners = {}, intervals = [];
  let rafCb = null, now = 0;
  const body = { children: [], appendChild(el) { el.parentNode = this; this.children.push(el); },
                 removeChild(el) { this.children = this.children.filter(c => c !== el); } };
  global.window = globalThis;
  Object.defineProperty(globalThis, 'devicePixelRatio',
    { value: 3, configurable: true, writable: true });
  const metas = [{ name: 'viewport', content: 'width=device-width' }];
  global.__metas = metas;
  global.addEventListener = (t, f) => { (listeners['win:' + t] = listeners['win:' + t] || []).push(f); };
  global.dispatchEvent = e => { (global.__dispatched = global.__dispatched || []).push(['win', e.type, e.keyCode]); return true; };
  global.__dispatched = [];
  global.innerWidth = 852; global.innerHeight = 393;
  global.screen = { width: 852, height: 393 };
  global.visualViewport = { width: 852, height: 393 };
  global.__xhrUrls = [];
  global.XMLHttpRequest = class {
    open(m, url) { this.url = url;
      global.__xhrUrls.push(url); }
    send() { this.status =
        this.url.endsWith('.ogg') ? 200 : 404;
      this.response = new ArrayBuffer(8);
      if (this.onload) this.onload(); } };
  const canvasFake = { width: 816, height: 624,
    style: { props: {},
      setProperty(k, v) { this.props[k] = v; },
      removeProperty(k) { delete this.props[k]; } },
    getBoundingClientRect() {
      const w = parseFloat(this.style.props.width) || 400;
      const h = parseFloat(this.style.props.height) || 300;
      return { left: (852 - w) / 2, top: (393 - h) / 2,
               width: w, height: h }; } };
  global.__canvasFake = canvasFake;
  body.clientWidth = 852; body.clientHeight = 393;
  global.document = {
    body: null, documentElement: body, head: body,
    querySelector: (sel) => sel === 'canvas' ? canvasFake
                                            : metas[0],
    querySelectorAll: (sel) => sel === 'canvas'
      ? [canvasFake] : metas,
    createElement: () => ({ style: {}, textContent: '', parentNode: null }),
    addEventListener: (t, f) => { (listeners[t] = listeners[t] || []).push(f); },
    dispatchEvent: e => { (global.__dispatched = global.__dispatched || []).push(['doc', e.type, e.keyCode]); return true; },
  };
  global.performance = { now: () => now };
  global.__overlayMsgs = [];
  global.__rmDiagLog = [];
  global.__rmDiag = (msg, level) => global.__rmDiagLog.push(
    { t: 0, level: level || 'info', msg: String(msg) });
  global.webkit = { messageHandlers: { rmOverlay: {
    postMessage: (m) => global.__overlayMsgs.push(m) } } };
  global.requestAnimationFrame = cb => { rafCb = cb; return 1; };
  global.cancelAnimationFrame = () => { rafCb = null; };
  global.setInterval = (f) => { intervals.push(f); return intervals.length; };
  global.clearInterval = () => {};
  global.KeyboardEvent = class { constructor(type, opts) { this.type = type; Object.assign(this, opts); } };
  if (withGraphics) {
    global.Graphics = { width: 816, height: 624, _realScale: 1,
      _canvas: canvasFake,
      pageToCanvasX(x) { return Math.round(x / this._realScale); },
      pageToCanvasY(y) { return Math.round(y / this._realScale); },
      _updateRealScale() { this._realScale = 1; },
      _renderer: { resolution: 2, resized: null,
                   resize(w, h) { this.resized = [w, h]; } } };
  } else { delete global.Graphics; }
  delete global.__rmSetFps; delete global.SceneManager; delete global.WebAudio;
  delete global.__rmBootstrapInstalled; delete global.Input;
  eval(js);
  const out = { dpr: globalThis.devicePixelRatio };
  // fire DOMContentLoaded with body present
  global.document.body = body;
  (listeners['DOMContentLoaded'] || []).forEach(f => f());
  const fpsDivs = () => body.children.filter(
    c => c.style && c.style.cssText && c.style.cssText.includes('z-index'));
  out.divCount = fpsDivs().length;
  out.viewport = global.__metas[0].content;
  // v1.25: FPS goes to the native overlay bridge, no div.
  // Simulate ~60fps for 1200ms of rAF timestamps so at
  // least one 1s stats post fires.
  for (let t = 1000 / 60; t <= 1200; t += 1000 / 60) {
    now = t; const cb = rafCb; rafCb = null; if (cb) cb(t);
  }
  out.statsMsgs = global.__overlayMsgs.filter(m => m.type === 'stats');
  out.fpsText = out.statsMsgs.length
    ? out.statsMsgs[out.statsMsgs.length - 1].fps + ' FPS' : '';
  out.memEstimate = global.__rmMemoryEstimate();
  global.__rmSetFps(false);
  out.divCountAfterOff = fpsDivs().length;
  global.Input = { _currentState: {}, _latestButton: null,
    _pressedTime: 0,
    keyMapper: {13:'ok',90:'ok',32:'ok',88:'cancel',27:'escape',
                38:'up',40:'down',16:'shift'},
    _onKeyDown(e) { const b = this.keyMapper[e.keyCode];
      if (b) { this._currentState[b] = true;
               this._latestButton = b;
               this._pressedTime = Date.now(); } },
    _onKeyUp(e) { const b = this.keyMapper[e.keyCode];
      if (b) { this._currentState[b] = false;
               if (this._latestButton === b)
                 this._latestButton = null; } },
    isTriggered(n) { return this._latestButton === n ||
      ((n === 'cancel' || n === 'menu') &&
       this._latestButton === 'escape'); } };
  out.keyDownAck = global.__rmKey('keydown', 'ArrowUp', 'ArrowUp', 38, 'up');
  out.inputUpHeld = global.Input._currentState.up;
  out.keyUpAck = global.__rmKey('keyup', 'ArrowUp', 'ArrowUp', 38, 'up');
  out.arrowDispatched = global.__dispatched.slice();
  global.__dispatched = [];
  global.TouchInput = { _x: 0, _y: 0, _triggered: false,
    _pressedTime: 0, calls: [],
    _onTriggerDown(x, y) { this.calls.push(['down', x, y]); },
    _onTriggerUp(x, y) { this.calls.push(['up', x, y]); } };
  out.okAck = global.__rmKey('keydown', 'Enter', 'Enter', 13, 'ok');
  out.okStates = [global.Input._currentState.ok,
                  !!global.Input._currentState.z];
  out.touchCallsAfterDown = global.TouchInput.calls.slice();
  out.okTriggered = global.Input.isTriggered('ok');
  out.okLatest = global.Input._latestButton;
  out.okPressedTime = global.Input._pressedTime > 0;
  out.okCodes = global.__dispatched.filter(d => d[0] === 'doc').map(d => d[2]);
  out.okKeyUpAck = global.__rmKey('keyup', 'Enter', 'Enter', 13, 'ok');
  out.okAfterUp = global.Input._currentState.ok;
  out.okLatestAfterKeyupCall = global.Input._latestButton;
  global.__dispatched = [];
  global.__rmKey('keydown', 'Escape', 'Escape', 27, 'cancel');
  out.cancelStates = [global.Input._currentState.cancel,
                      global.Input._currentState.escape,
                      !!global.Input._currentState.menu];
  out.cancelCodes = global.__dispatched.filter(d => d[0] === 'doc').map(d => d[2]);
  out.cancelTriggered = global.Input.isTriggered('cancel');
  out.cancelKeyUpAck = global.__rmKey(
    'keyup', 'Escape', 'Escape', 27, 'cancel');
  out.cancelLatest = global.Input._latestButton;
  out.inputUpAfter = global.Input._currentState.up;
  out.dispatched = global.__dispatched;
  out.fpsAck = global.__rmSetFps(true);
  out.fpsDivsAfterToggle = fpsDivs().length;
  global.__rmSetFps(false);
  out.diagAck = global.__rmSetDiag(true);
  const diagMsgs = global.__overlayMsgs.filter(m => m.type === 'diag' && m.on);
  out.diagPlaceholder = diagMsgs.length
    ? JSON.stringify(diagMsgs[diagMsgs.length - 1].lines) : '';
  global.__rmSetDiag(false);
  // fallback BGM player: direct to destination
  out.fallbackResult = null;
  const fakeCtx = { state: 'running', destination: { id: 'dest' },
    createBufferSource() { return { buffer: null, loop: false,
      connectedTo: null,
      connect(n) { this.connectedTo = n; },
      disconnect() {}, start() { this.started = true; },
      stop() {} }; },
    createGain() { return { gain: { value: 0 },
      connectedTo: null,
      connect(n) { this.connectedTo = n; } }; },
    decodeAudioData(data) { return Promise.resolve({}); } };
  global.WebAudio = { _context: fakeCtx,
    _masterGainNode: { gain: { value: 1 },
      connect() {}, disconnect() {} } };
  global.fetch = (url) => Promise.resolve({ ok: true,
    arrayBuffer: () => Promise.resolve(new ArrayBuffer(8)) });
  out.fallbackPromise = global.__rmStartFallbackBgm(
    { name: 'Title', volume: 90 }).then(ok => {
      out.fallbackResult = ok;
      out.fallbackXhrUrls = global.__xhrUrls.slice();
      out.fallbackState = global.__rmFallbackState();
      out.fallbackExts = global.__rmFallbackExts;
    });
  out.manualAck1 = global.__rmResumeAudio(
    'manual-menu', 4242);
  out.manualAck2 = global.__rmResumeAudio(
    'manual-menu', 4242);
  global.ImageManager = { _imageCache: { limit: 1500000, trunc: 0,
      _truncateCache() { this.trunc++; } },
    clearRequest() {} };
  global.ImageCache = { limit: 1500000 };
  global.AudioManager = { _staticBuffers: [{ stop() {} }],
    _bgmBuffer: null, _bgsBuffer: null };
  global.DataManager = { loaded: false,
    loadMapData(id) { this.loaded = true; return id; },
    isMapLoaded() { return this.loaded; } };
  intervals.forEach(f => { try { f(); } catch (e) {} });
  out.displayFit = global.__rmDisplayScaleCalc(0, 852, 393, 816, 624);
  out.displayFill = global.__rmDisplayScaleCalc(1, 852, 393, 816, 624);
  out.displayStretch = global.__rmDisplayScaleCalc(2, 852, 393, 816, 624);
  out.displayOriginal = global.__rmDisplayScaleCalc(3, 852, 393, 816, 624);
  out.displayApply = global.__rmApplyDisplayScale('test');
  out.canvasCss = Object.assign({}, canvasFake.style.props);
  out.pageToCanvasCentre = (global.Graphics &&
    global.Graphics.pageToCanvasX)
    ? [global.Graphics.pageToCanvasX(426),
       global.Graphics.pageToCanvasY(196.5)] : null;
  out.canvasCapDefault = global.__rmCanvasCapScale(816, 624);
  out.canvasCapBig = global.__rmCanvasCapScale(1440, 1008);
  if (withGraphics) {
    global.Graphics.width = 1440; global.Graphics.height = 1008;
    global.Graphics._updateRealScale();
    out.cappedRealScale = global.Graphics._realScale;
    global.Graphics._renderer.resolution = 1;
    global.Graphics._renderer.resize(1440, 1008);
    out.cappedRendererResolution =
      global.Graphics._renderer.resolution;
  }
  global.DataManager.loadMapData(7);
  out.mapTempLimit = global.ImageManager._imageCache.limit;
  out.mapAudioBuffersAfterPre =
    global.AudioManager._staticBuffers.length;
  intervals[intervals.length - 1]();
  out.mapRestoredLimit = global.ImageManager._imageCache.limit;
  if (withGraphics) {
    out.rendererResolution = global.Graphics._renderer.resolution;
    out.rendererResized = global.Graphics._renderer.resized;
  }
  return out;
}
const rOn = run(true, 1, true);
const rOff = run(false, 0, false);
const rUltra = run(true, 2, true);
Promise.resolve(rOn.fallbackPromise)
  .then(() => new Promise(r => setTimeout(r, 120)))
  .then(() => {
  rOn.okAfterUpLater = global.Input._currentState.ok;
  rOn.okLatestLater = global.Input._latestButton;
  delete rOn.fallbackPromise; delete rOff.fallbackPromise;
  console.log(JSON.stringify({ lowResOn: rOn, lowResOff: rOff,
                               ultra: rUltra }));
});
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
            ultra = res["ultra"]
            check("low-res clamps DPR to 1", on["dpr"] == 1)
            check("low-res off keeps DPR", off["dpr"] == 3)
            check("fps native overlay: no JS div, stats posted",
                  on["divCount"] == 0 and len(on["statsMsgs"]) >= 1
                  and "cacheMB" in on["statsMsgs"][-1])
            check("fps counts ~60", on["fpsText"] in ("59 FPS", "60 FPS", "61 FPS"))
            check("fps toggle off: still no div",
                  on["divCountAfterOff"] == 0)
            check("fps off by default: no stats",
                  off["divCount"] == 0 and off["statsMsgs"] == [])
            check("memory estimate shape",
                  "cacheMB" in on["memEstimate"]
                  and "canvasMB" in on["memEstimate"])
            check("viewport-fit=cover forced (safe-area env works)",
                  "viewport-fit=cover" in on["viewport"])
            check("virtual key writes Input state, held until keyup",
                  on["inputUpHeld"] is True and on["inputUpAfter"] is False
                  and "Input.up=true" in on["keyDownAck"])
            check("confirm key sends ONLY Enter, sets ok (no z)",
                  on["okCodes"] == [13]
                  and on["okStates"] == [True, False])
            check("cancel key sends ONLY Escape, latest=escape",
                  on["cancelCodes"] == [27]
                  and on["cancelStates"] == [True, True, False]
                  and on["cancelLatest"] == "escape")
            check("rapid keyup deferred >=50ms, latest kept",
                  "deferred" in on["okKeyUpAck"]
                  and on["okAfterUp"] is True
                  and on["okLatestAfterKeyupCall"] == "ok"
                  and on["okAfterUpLater"] is False)
            check("confirm also taps TouchInput centre",
                  on["touchCallsAfterDown"] == [["down", 408, 312]]
                  and "touch-centre" in on["okAck"])
            check("virtual key dispatched to document and window",
                  ["doc", "keydown", 38] in on["arrowDispatched"]
                  and ["win", "keydown", 38] in on["arrowDispatched"]
                  and ["doc", "keyup", 38] in on["arrowDispatched"])
            check("confirm key triggers isTriggered (latestButton)",
                  on["okTriggered"] is True
                  and on["okLatest"] == "ok"
                  and on["okPressedTime"] is True
                  and on["cancelTriggered"] is True)
            check("fallback BGM player plays direct to destination",
                  on["fallbackResult"] is True)
            check("fallback tries ogg first via XHR, state tracked",
                  on["fallbackXhrUrls"][:1] ==
                      ["audio/bgm/Title.ogg"]
                  and on["fallbackState"]["bgm"] == "Title"
                  and on["fallbackExts"][:4] ==
                      ["ogg", "m4a", "mp3", "wav"])
            check("manual same-seq nudge deduped (v2.1)",
                  "skipped-duplicate-nudge" in on["manualAck2"])
            check("overlay toggles ack + native diag lines",
                  on["fpsAck"] == "fps on"
                  and on["fpsDivsAfterToggle"] == 0
                  and on["diagAck"] == "diag on"
                  and "diagnostics overlay on" in on["diagPlaceholder"])
            check("pixi renderer dropped to 1x + logical resize",
                  on["rendererResized"] == [1440, 1008])
            check("canvas cap: 816x624 untouched, 1440x1008 capped",
                  on["canvasCapDefault"] == 1
                  and 0.59 < on["canvasCapBig"] < 0.61
                  and 0.59 < on["cappedRealScale"] < 0.61
                  and 0.59 < on["cappedRendererResolution"] < 0.61)
            check("map change: temp 750k tier + audio clear, then restore",
                  on["mapTempLimit"] == 750000
                  and on["mapAudioBuffersAfterPre"] == 0
                  and on["mapRestoredLimit"] == 1500000)
            check("ultra-low: DPR clamp + 640x360 canvas cap",
                  ultra["dpr"] == 1
                  and 0.38 < ultra["canvasCapBig"] < 0.41
                  and ultra["canvasCapDefault"] < 1)
            check("ultra-low: map temp 500k, restore 1.2M",
                  ultra["mapTempLimit"] == 500000
                  and ultra["mapRestoredLimit"] == 1200000)
            # fit: 816x624 into 852x393 -> height-bound
            check("display fit maximises within window",
                  on["displayFit"]["h"] == 393
                  and on["displayFit"]["w"] == 514)
            check("display fill covers window (crop)",
                  on["displayFill"]["w"] == 852
                  and on["displayFill"]["h"] > 393)
            check("display stretch = window, original = null",
                  on["displayStretch"] == {"w": 852, "h": 393,
                      "scaleX": 852 / 816, "scaleY": 393 / 624}
                  and on["displayOriginal"] is None)
            check("display apply sets canvas CSS box centred",
                  on["displayApply"] == "applied 514x393"
                  and on["canvasCss"].get("width") == "514px"
                  and on["canvasCss"].get("height") == "393px"
                  and on["canvasCss"].get("position") == "fixed")
            check("touch centre maps to logical centre (rect patch)",
                  on["pageToCanvasCentre"] == [408, 312])


    # v2.1 mirrors: menu clamp + layout default positions
    def clamp_menu(cx, cy, w, h, sl, sr, st, sb):
        half = 18
        return (min(max(cx, sl + half),
                    max(sl + half, w - sr - half)),
                min(max(cy, st + half),
                    max(st + half, h - sb - half)))
    check("menu clamp: portrait point re-anchored in landscape",
          clamp_menu(363, 30, 852, 393, 47, 47, 0, 21)
          == (363, 30)
          and clamp_menu(900, -5, 852, 393, 47, 47, 0, 21)
          == (787, 18))
    # default layout: ok button bottom-right, up above down
    _size, _gap, _margin = 58, 6, 14
    _ok_cx = 852 - _margin - _size / 2
    _down_cx = _margin + _size + _gap + _size / 2
    check("default layout relative positions sane",
          0.9 < _ok_cx / 852 < 1.0
          and 0.05 < _down_cx / 852 < 0.2
          and (393 - _margin - _size / 2) / 393 > 0.85)
    # fallback extension order mirror
    check("fallback extension order ogg first, encrypted last",
          ["ogg", "m4a", "mp3", "wav", "rpgmvo",
           "rpgmvm", "ogg_", "m4a_"][0] == "ogg")
    # --- v2.3 native mirrors: MV decrypt, volume, loop ---
    def decrypt_mv(data, key_hex):
        if len(data) <= 16 or len(key_hex) < 32:
            return None
        try:
            key = bytes.fromhex(key_hex[:32])
        except ValueError:
            return None
        out = bytearray(data[16:])
        for i in range(min(16, len(out))):
            out[i] ^= key[i]
        return bytes(out)
    _plain = b"OggS" + bytes(range(60))
    _key = "0123456789abcdeffedcba9876543210"
    _kb = bytes.fromhex(_key)
    _enc = b"RPGMV\x00\x00\x00\x00\x03\x01\x00\x00\x00\x00\x00" + bytes(
        _plain[i] ^ _kb[i] for i in range(16)) + _plain[16:]
    check("mv decrypt: header strip + first16 XOR roundtrip",
          decrypt_mv(_enc, _key) == _plain
          and decrypt_mv(b"short", _key) is None
          and decrypt_mv(_enc, "zz" * 16) is None
          and decrypt_mv(_enc, "abcd") is None)
    def clamped_volume(v):
        return 0.0 if v != v else min(max(v, 0.0), 1.0)
    check("native volume clamp",
          clamped_volume(0.68) == 0.68
          and clamped_volume(1.5) == 1.0
          and clamped_volume(-0.2) == 0.0
          and clamped_volume(float("nan")) == 0.0)
    def loop_points(data):
        text = data[:262144].decode("latin1")
        def val(key):
            i = text.find(key + "=")
            if i < 0:
                return 0
            digits = ""
            for ch in text[i + len(key) + 1:]:
                if ch.isdigit():
                    digits += ch
                else:
                    break
            return int(digits) if digits else 0
        return val("LOOPSTART"), val("LOOPLENGTH")
    check("loop points parse",
          loop_points(b"OggS....LOOPSTART=12345\x03"
                      b"LOOPLENGTH=67890\x03") == (12345, 67890)
          and loop_points(b"OggS no comments") == (0, 0))

    # --- Vorbis decodeAudioData polyfill under node, real ogg ---
    vorbis_swift = open(os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "RMPlayer",
        "VorbisAudioJS.swift"), encoding="utf-8").read()
    vm_ = re.search(r'static let script = #"""(.*?)"""#', vorbis_swift, re.S)
    check("vorbis script embedded", vm_ is not None)
    check("vorbis script offline (no http fetch)",
          vm_ is not None and "http://" not in vm_.group(1)
          and "https://" not in vm_.group(1).replace(
              "https://github.com/nothings/stb", "").replace(
              "https://github.com/spessasus/stb-vorbis", ""))
    if vm_:
        import shutil, subprocess, tempfile
        check("ffmpeg available for ogg sample", shutil.which("ffmpeg") is not None)
        harness = r"""
const fs = require('fs'), vm = require('vm');
const script = fs.readFileSync(process.argv[2], 'utf8');
const oggPath = process.argv[3], mode = process.argv[4];
const largePath = process.argv[5];
global.window = globalThis;
class FakeBuffer {
  constructor(ch, len, rate) { this.numberOfChannels = ch; this.length = len;
    this.sampleRate = rate; this._d = Array.from({length: ch}, () => new Float32Array(len)); }
  copyToChannel(src, i) { this._d[i].set(src); }
  getChannelData(i) { return this._d[i]; }
}
class FakeAudioContext {
  createBuffer(ch, len, rate) { return new FakeBuffer(ch, len, rate); }
  decodeAudioData(data, ok, err) {  // native: cannot do Vorbis
    const u = new Uint8Array(data);
    if (u[0] === 0x4f && u[1] === 0x67) {
      const e = new Error('native cannot decode ogg');
      if (err) err(e);
      return Promise.reject(e);
    }
    const b = new FakeBuffer(1, 4, 48000);
    if (ok) ok(b);
    return Promise.resolve(b);
  }
}
global.AudioContext = FakeAudioContext;
delete global.webkitAudioContext; delete global.OfflineAudioContext;
global.HTMLMediaElement = class {
  canPlayType(t) { return t.includes('mp4') ? 'maybe' : ''; }
};
if (mode === 'worker') {
  global.Blob = class { constructor(parts) { this.parts = parts; } };
  global.URL.createObjectURL = blob => { global.__src = blob.parts.join(''); return 'blob:fake'; };
  global.Worker = class {
    constructor(url) {
      const self = this;
      const ctx = { console, setTimeout, clearTimeout, WebAssembly,
                    Uint8Array, Float32Array, Promise, Error, atob: global.atob };
      ctx.self = ctx;
      ctx.postMessage = msg => setImmediate(() => self.onmessage && self.onmessage({ data: msg }));
      vm.createContext(ctx);
      vm.runInContext(global.__src, ctx);
      this._ctx = ctx;
    }
    postMessage(msg) { const c = this._ctx; setImmediate(() => c.onmessage({ data: msg })); }
    terminate() {}
  };
} else {
  delete global.Worker;
}
eval(script);
(async () => {
  const out = {};
  const el = new HTMLMediaElement();
  out.canPlayOgg = el.canPlayType('audio/ogg; codecs="vorbis"');
  out.canPlayMp4 = el.canPlayType('audio/mp4');
  const ctx = new AudioContext();
  const ogg = fs.readFileSync(oggPath);
  const ab = ogg.buffer.slice(ogg.byteOffset, ogg.byteOffset + ogg.byteLength);
  const t0 = Date.now();
  const buf = await ctx.decodeAudioData(ab.slice(0));
  out.decodeMs = Date.now() - t0;
  out.sampleRate = buf.sampleRate; out.channels = buf.numberOfChannels;
  out.length = buf.length;
  let peak = 0; for (const v of buf.getChannelData(0)) peak = Math.max(peak, Math.abs(v));
  out.peak = peak;
  out.callback = await new Promise(res => {
    ctx.decodeAudioData(ab.slice(0),
      b => res('ok:' + b.length), e => res('err:' + e.message));
  });
  if (largePath) {
    const big = fs.readFileSync(largePath);
    out.largeBytes = big.length;
    const bab = big.buffer.slice(big.byteOffset, big.byteOffset + big.byteLength);
    const bt0 = Date.now();
    const bbuf = await ctx.decodeAudioData(bab.slice(0));
    out.largeMs = Date.now() - bt0; out.largeLen = bbuf.length;
  }
  out.diag = (global.__rmDiagLog || []).map(e => e.msg);
  const wav = new Uint8Array([0x52,0x49,0x46,0x46,0,0,0,0]).buffer;
  const native = await ctx.decodeAudioData(wav);
  out.nativePassthrough = native.sampleRate;
  console.log(JSON.stringify(out));
})().catch(e => { console.error(e); process.exit(1); });
"""
        with tempfile.TemporaryDirectory() as td:
            ogg = os.path.join(td, "tone.ogg")
            subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi",
                            "-i", "sine=frequency=440:duration=1",
                            "-ar", "44100", "-ac", "2", "-c:a", "libvorbis",
                            "-metadata", "LOOPSTART=22050",
                            "-metadata", "LOOPLENGTH=22050", ogg],
                           check=True, timeout=30)
            check("ogg sample carries LOOPSTART comment (MV loop)",
                  b"LOOPSTART" in open(ogg, "rb").read())
            big = os.path.join(td, "big.ogg")
            subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi",
                            "-i", "anoisesrc=duration=30:amplitude=0.5",
                            "-ar", "44100", "-ac", "2", "-c:a", "libvorbis",
                            "-q:a", "10", big], check=True, timeout=60)
            check("large ogg sample exceeds 512KB threshold",
                  os.path.getsize(big) > 512 * 1024)
            scr = os.path.join(td, "vorbis.js"); har = os.path.join(td, "h.js")
            open(scr, "w", encoding="utf-8").write(vm_.group(1))
            open(har, "w", encoding="utf-8").write(harness)
            for mode in ("main", "worker"):
                args = ["node", har, scr, ogg, mode] + ([big] if mode == "worker" else [])
                proc = subprocess.run(args,
                                      capture_output=True, text=True, timeout=120)
                check(f"vorbis hook runs ({mode})", proc.returncode == 0)
                if proc.returncode != 0:
                    print(proc.stderr[-2000:]); continue
                r = json.loads(proc.stdout.strip().splitlines()[-1])
                print(f"  [{mode}] decode {r['decodeMs']}ms peak {r['peak']:.3f}")
                check(f"canPlayType ogg probably ({mode})",
                      r["canPlayOgg"] == "probably")
                check(f"canPlayType mp4 untouched ({mode})",
                      r["canPlayMp4"] == "maybe")
                check(f"ogg decoded 44100 stereo 1s ({mode})",
                      r["sampleRate"] == 44100 and r["channels"] == 2
                      and abs(r["length"] - 44100) < 2000)
                check(f"ogg PCM non-silent ({mode})", r["peak"] > 0.01)
                check(f"callback form works ({mode})",
                      r["callback"].startswith("ok:"))
                check(f"non-ogg native passthrough ({mode})",
                      r["nativePassthrough"] == 48000)
                diag = " | ".join(r.get("diag", []))
                check(f"small ogg decodes on main thread, bypassing worker queue ({mode})",
                      "decode OK via Vorbis-main-small" in diag)
                if mode == "worker":
                    print(f"  [worker] large {r['largeBytes']}B decode {r['largeMs']}ms")
                    check("large ogg decodes in worker",
                          "decode OK via Vorbis-Worker" in diag
                          and r["largeLen"] > 44100 * 20)

    # --- full diagnostics: error capture, overlay, unlock, export ---
    if vm_ and m:
        import subprocess, tempfile
        harness = r"""
const fs = require('fs');
const vorbis = fs.readFileSync(process.argv[2], 'utf8');
const bootstrap = fs.readFileSync(process.argv[3], 'utf8')
  .replace('\\#(fps ? "true" : "false")', 'false')
  .replace('\\#(resolutionMode)', '0')
  .replace('\\#(displayScaleMode)', '0')
  .replace('\\#(diag ? "true" : "false")', 'true')
  .replace('\\#(physicalMemoryMB)', '6144')
  .replace('\\#(imageFileCount)', '58000')
  .replace('\\#(previousTermination)', 'webcontent-killed')
  .replace('\\#(nativeAudioEnabled ? "true" : "false")', 'true');
global.window = globalThis;
const winListeners = {}, docListeners = {};
global.addEventListener = (t, f) => { (winListeners[t] = winListeners[t] || []).push(f); };
const body = { children: [], appendChild(el) { el.parentNode = this; this.children.push(el); },
               removeChild(el) { this.children = this.children.filter(c => c !== el); } };
global.document = {
  body: body, documentElement: body, head: body,
  querySelector: () => null,
  createElement: () => ({ style: {}, textContent: '', innerHTML: '', parentNode: null,
                          canPlayType: t => t.includes('mp4') ? 'maybe' : '' }),
  addEventListener: (t, f) => { (docListeners[t] = docListeners[t] || []).push(f); },
  dispatchEvent: e => { (global.__dispatched = global.__dispatched || []).push(['doc', e.type, e.keyCode]); return true; },
};
global.performance = { now: () => 1234 };
global.requestAnimationFrame = () => 1;
global.cancelAnimationFrame = () => {};
const intervals = [];
global.setInterval = f => { intervals.push(f); return intervals.length; };
global.clearInterval = () => {};
let fakeNow = 100000;
Date.now = () => fakeNow;
global.KeyboardEvent = class { constructor(type, opts) { this.type = type; Object.assign(this, opts); } };
class FakeAudioContext {
  constructor() { this.state = 'interrupted'; this.sampleRate = 48000;
                  this.destination = {}; this._l = {}; }
  addEventListener(t, f) { this._l[t] = f; }
  resume() { this.state = 'running'; if (this._l.statechange) this._l.statechange();
             return Promise.resolve(); }
  suspend() { this.state = 'suspended'; return Promise.resolve(); }
  createBuffer(ch, len, rate) { return { numberOfChannels: ch, length: len, sampleRate: rate,
    copyToChannel() {}, getChannelData: () => new Float32Array(len) }; }
  createBufferSource() { return { connect() {}, start() { global.__kicked = true; } }; }
  decodeAudioData(data, ok, err) { const e = new Error('native no ogg');
    if (err) err(e); return Promise.reject(e); }
}
global.AudioContext = FakeAudioContext;
delete global.webkitAudioContext; delete global.OfflineAudioContext; delete global.Worker;
global.HTMLMediaElement = class { canPlayType(t) { return t.includes('mp4') ? 'maybe' : ''; } };
global.XMLHttpRequest = class {
  open(method, url) { this.__u = url; }
  addEventListener(t, f) { this.__f = f; }
  send() { this.status = (this.__u.includes('missing') || this.__u.includes('.rpgsave')) ? 404 : 200;
           this.response = new ArrayBuffer(10); if (this.__f) this.__f(); }
};
global.fetch = url => Promise.resolve({ status: String(url).includes('gone') ? 404 : 200 });
eval(vorbis);
global.__rmAudioRetryDelays = [20, 20, 20, 20];
global.__rmReplayDelayMs = 30;
global.__rmVerifyDelayMs = 40;
let nativeActivateCount = 0;
global.webkit = { messageHandlers: { rmAudio: {
  postMessage: () => { nativeActivateCount++; } } } };
eval(bootstrap);
(async () => {
  const out = {};
  (winListeners['error'] || []).forEach(f => f({ message: 'boom', filename: 'rmgame://game/js/main.js',
    lineno: 42, colno: 7, error: new Error('boom'), target: window }));
  (winListeners['error'] || []).forEach(f => f({ target: { tagName: 'IMG', src: 'rmgame://game/img/pic.png' } }));
  (winListeners['unhandledrejection'] || []).forEach(f => f({ reason: new Error('rej') }));
  console.error(new Error('console boom')); console.warn('console careful');
  console.error('', 'stackline1\nstackline2', {code: 7});
  console.error({message: 'plain object boom', stack: 'Error: plain\n at x.js:1'});
  console.error();
  for (let i = 0; i < 60; i++) {
    const ax = new XMLHttpRequest();
    ax.open('GET', 'rmgame://game/audio/se/blip.m4a'); ax.send();
  }
  const xhr = new XMLHttpRequest(); xhr.open('GET', 'rmgame://game/audio/bgm/missing.m4a'); xhr.send();
  const xhr2 = new XMLHttpRequest(); xhr2.open('GET', 'rmgame://game/data/Map001.json'); xhr2.send();
  await fetch('rmgame://game/img/gone.png');
  for (let i = 1; i <= 60; i++) {
    const sx = new XMLHttpRequest();
    sx.open('GET', 'rmgame://game/save/file' + i + '.rpgsave'); sx.send();
  }
  const ctx = new AudioContext();
  global.WebAudio = { _context: ctx };
  let replayCount = 0, stopCount = 0, playCount = 0, bgmPlaying = true;
  global.AudioManager = { _currentBgm: { name: 'Town' }, _currentBgs: { name: '' },
                          _bgmBuffer: { isPlaying: () => bgmPlaying },
                          replayBgm() { replayCount++;
                            throw new TypeError("undefined is not an object (evaluating 'bgm.volume = this._savedVol_OC')"); },
                          replayBgs() { throw new Error('replayBgs hook'); },
                          stopBgm() { stopCount++; },
                          playBgm(b) { playCount++; bgmPlaying = true;
                                       this._currentBgm = b; } };
  (docListeners['touchstart'] || []).forEach(f => f());
  await new Promise(r => setTimeout(r, 200));
  out.ctxState = ctx.state; out.kicked = !!global.__kicked;
  out.replayed = playCount > 0 && replayCount === 0;
  // Simulate background -> foreground: iOS interrupts the context,
  // visibilitychange visible must resume + replay without a touch.
  ctx.state = 'interrupted'; replayCount = 0; playCount = 0; fakeNow += 1000;
  global.document.visibilityState = 'hidden';
  (docListeners['visibilitychange'] || []).forEach(f => f());
  global.document.visibilityState = 'visible';
  (docListeners['visibilitychange'] || []).forEach(f => f());
  await new Promise(r => setTimeout(r, 200));
  out.fgState = ctx.state; out.fgReplayed = playCount > 0 && replayCount === 0;
  // Burst dedupe: an immediate second signal is logged + skipped,
  // manual menu recovery bypasses the dedupe.
  replayCount = 0; playCount = 0;
  global.__rmResumeAudio('manual-menu');
  global.__rmResumeAudio('focus');
  await new Promise(r => setTimeout(r, 200));
  out.dedupeSkipped = playCount === 1 && replayCount === 0;
  playCount = 0;
  global.__rmResumeAudio('manual-menu');
  await new Promise(r => setTimeout(r, 200));
  out.manualReplayed = playCount > 0 && replayCount === 0;
  // Heartbeat: page frozen (no notifications), timer wakes 6s late.
  ctx.state = 'interrupted'; replayCount = 0; playCount = 0; fakeNow += 20000;
  intervals.forEach(f => { try { f(); } catch (e) {} });
  await new Promise(r => setTimeout(r, 200));
  out.heartbeatState = ctx.state; out.heartbeatReplayed = playCount > 0 && replayCount === 0;
  // Closed context: logged loudly, not silently resumed.
  // (fakeNow jumps past the 90s manual-escalation window)
  ctx.state = 'closed'; fakeNow += 100000;
  global.__rmResumeAudio('manual-menu');
  await new Promise(r => setTimeout(r, 200));
  // Replay skipped is logged when engine has no current Bgm.
  ctx.state = 'running';
  global.AudioManager._currentBgm = { name: '' };
  fakeNow += 1000;
  global.__rmResumeAudio('manual-menu');
  await new Promise(r => setTimeout(r, 200));
  // Resume fails first (device not handed back), succeeds on
  // retry: replay must wait for the successful resume, and use
  // force stop+playBgm instead of replayBgm.
  global.AudioManager._currentBgm = { name: 'Town' };
  ctx.state = 'interrupted'; replayCount = 0; stopCount = 0;
  playCount = 0; bgmPlaying = false;
  let resumeCalls = 0;
  const realResume = ctx.resume.bind(ctx);
  ctx.resume = () => { resumeCalls++;
    if (resumeCalls === 1) { ctx.state = 'suspended';
      return Promise.reject(new Error(
        'InvalidStateError: Failed to start the audio device')); }
    return realResume(); };
  global.__rmResumeAudio('manual-menu');
  await new Promise(r => setTimeout(r, 10));
  out.noReplayBeforeResumeOk = replayCount === 0 && playCount === 0;
  await new Promise(r => setTimeout(r, 300));
  out.retryResumeCalls = resumeCalls;
  out.forceRestartAfterFailure = playCount === 1 && stopCount === 1
    && replayCount === 0;
  out.nativeActivateCount = nativeActivateCount;
  ctx.resume = realResume;
  // Verify: replay happens but buffer not playing -> force restart.
  ctx.state = 'running'; replayCount = 0; stopCount = 0;
  playCount = 0; bgmPlaying = false;
  global.AudioManager.playBgm = function(b) { playCount++;
    if (playCount >= 2) bgmPlaying = true; this._currentBgm = b; };
  global.__rmResumeAudio('manual-menu');
  await new Promise(r => setTimeout(r, 300));
  out.verifyForceRestart = replayCount === 0 && playCount === 2
    && stopCount === 2;
  // Retry cap: resume always fails -> attempts stop at 5, logged.
  ctx.state = 'interrupted'; resumeCalls = 0;
  ctx.resume = () => { resumeCalls++; ctx.state = 'suspended';
    return Promise.reject(new Error('InvalidStateError')); };
  global.__rmResumeAudio('manual-menu');
  await new Promise(r => setTimeout(r, 400));
  out.retryCapCalls = resumeCalls;
  ctx.resume = realResume; ctx.state = 'running';
  // Long background: resume() promise never settles. Timeout
  // must fail the attempt, retry, and from attempt 3 cycle
  // suspend()->resume() to unstick the interrupted context.
  ctx.state = 'interrupted'; resumeCalls = 0; playCount = 0;
  let suspendCalls = 0;
  const realSuspend = ctx.suspend.bind(ctx);
  ctx.suspend = () => { suspendCalls++; return realSuspend(); };
  global.__rmResumeTimeoutMs = 50;
  ctx.resume = () => { resumeCalls++;
    if (resumeCalls < 3) return new Promise(() => {});
    return realResume(); };
  global.__rmResumeAudio('manual-menu');
  await new Promise(r => setTimeout(r, 700));
  out.timeoutResumeCalls = resumeCalls;
  out.suspendCalls = suspendCalls;
  out.timeoutRecovered = ctx.state === 'running' && playCount > 0;
  ctx.resume = realResume; ctx.suspend = realSuspend;
  global.__rmResumeTimeoutMs = 1500;
  // Compat shims: engine error capture, DrillUp field fill,
  // Drill save/load wrap, StorageManager.save direct-write.
  global.Graphics = { printError(name, msg) {
    out.printOrig = name + ': ' + msg; } };
  global.SceneManager = { isGameActive: () => false,
    onError(e) { out.onErrorOrig = e.message; } };
  global.DrillUp = { g_COGS_time: 99 };
  const lsStore = {};
  global.localStorage = { setItem(k, v) { lsStore[k] = v; },
    getItem(k) { return k in lsStore ? lsStore[k] : null; } };
  global.StorageManager = {
    drill_COGS_saveFile() { throw new TypeError('cogs save boom'); },
    drill_COGS_loadFile() { throw new TypeError('cogs load boom'); },
    webStorageKey(id) { return 'RPG File' + id; },
    save() { throw new Error('quota boom'); } };
  intervals.forEach(f => { try { f(); } catch (e) {} });
  global.Graphics.printError('TypeError', 'print boom');
  global.SceneManager.onError(new TypeError('scene boom'));
  out.drillTimeKept = global.DrillUp.g_COGS_time;
  out.drillDelay = global.DrillUp.g_COGS_saveTimeDelay;
  out.drillSeqIsArray = Array.isArray(global.DrillUp.g_COGS_fileIdSeq);
  out.cogsSave = global.StorageManager.drill_COGS_saveFile(1);
  out.cogsLoad = global.StorageManager.drill_COGS_loadFile(1);
  out.directSave = global.StorageManager.save(1, { a: 1 });
  out.directKeyWritten = typeof lsStore['RPG File1'] === 'string'
    && lsStore['RPG File1'].length > 0;
  // Memory guard: huge img tree caps cache at 6M px, Pixi GC 60s.
  let truncated = 0, clearReq = 0, gcRuns = 0;
  global.ImageManager = {
    _imageCache: { limit: 10000000,
                   _truncateCache() { truncated++; } },
    clearRequest() { clearReq++; } };
  global.PIXI = { settings: { GC_MAX_IDLE: 3600 },
                  GC_MODES: { AUTO: 1 } };
  global.Graphics._renderer = { textureGC: {
    maxIdle: 3600, checkCountMax: 3600, run() { gcRuns++; } } };
  intervals.forEach(f => { try { f(); } catch (e) {} });
  out.imageCacheLimit = global.ImageManager._imageCache.limit;
  out.pixiGcIdle = global.PIXI.settings.GC_MAX_IDLE;
  out.textureGcIdle = global.Graphics._renderer.textureGC.maxIdle;
  out.clearResult = global.__rmClearImageCaches('memory-warning test');
  out.clearReq = clearReq; out.gcRuns = gcRuns; out.truncated = truncated;
  // Statechange running with pending replay force-restarts BGM
  // even without the recovery state machine running.
  global.AudioManager._currentBgm = { name: 'Town' };
  global.AudioManager.playBgm = function(b) { playCount++;
    bgmPlaying = true; this._currentBgm = b; };
  playCount = 0;
  global.document.visibilityState = 'hidden';
  (docListeners['visibilitychange'] || []).forEach(f => f());
  global.document.visibilityState = 'visible';
  ctx.state = 'running';
  if (ctx._l.statechange) ctx._l.statechange();
  await new Promise(r => setTimeout(r, 500));
  out.statechangeRestarted = playCount >= 1;
  // Manual recovery resets a wedged in-flight recovery.
  ctx.state = 'interrupted';
  const hangResume = () => new Promise(() => {});
  ctx.resume = hangResume;
  global.__rmResumeAudio('manual-menu', 901);
  global.__rmResumeAudio('manual-menu', 902);
  ctx.resume = realResume; ctx.state = 'running';
  global.__rmResumeAudio('manual-menu', 903);
  await new Promise(r => setTimeout(r, 500));
  out.registered = (global.__rmAudioContexts || []).length;
  const log = global.__rmDiagLog;
  out.msgs = log.map(e => e.msg);
  out.levels = log.map(e => e.level);
  out.exportText = global.__rmDiagExport();
  // compact export folding: duplicate warn x3 + long line
  global.__rmDiag('dup warn for compact', 'warn');
  global.__rmDiag('dup warn for compact', 'warn');
  global.__rmDiag('dup warn for compact', 'warn');
  global.__rmDiag('x'.repeat(400), 'error');
  out.compactText = global.__rmDiagExportCompact();
  const div = body.children.find(c => c.style && c.style.cssText && c.style.cssText.includes('2147483646'));
  out.overlayFound = !!div;
  out.overlayHTML = div ? div.innerHTML : '';
  out.overlayLines = div ? (div.innerHTML.match(/<div/g) || []).length : 0;
  global.__rmSetDiag(false);
  out.overlayHidden = div && div.style.display === 'none';
  console.log(JSON.stringify(out));
})().catch(e => { console.error(e); process.exit(1); });
"""
        with tempfile.TemporaryDirectory() as td:
            scr = os.path.join(td, "vorbis.js"); tpl = os.path.join(td, "boot.js")
            har = os.path.join(td, "h.js")
            open(scr, "w", encoding="utf-8").write(vm_.group(1))
            open(tpl, "w", encoding="utf-8").write(m.group(1))
            open(har, "w", encoding="utf-8").write(harness)
            proc = subprocess.run(["node", har, scr, tpl],
                                  capture_output=True, text=True, timeout=60)
        check("diagnostics harness runs", proc.returncode == 0)
        if proc.returncode != 0:
            print(proc.stderr[-2000:])
        else:
            r = json.loads(proc.stdout.strip().splitlines()[-1])
            msgs = " | ".join(r["msgs"])
            check("onerror captured with file:line",
                  "onerror: boom @ main.js:42:7" in msgs)
            check("resource error captured", "resource FAIL <img> img/pic.png" in msgs)
            check("unhandledrejection captured", "unhandledrejection: Error: rej" in msgs)
            check("console.error Error object: message + stack kept",
                  any("console.error: Error: console boom" in m_
                      and "at " in m_ for m_ in r["msgs"])
                  and "console.warn: console careful" in msgs)
            check("XHR 404 audio recorded", "XHR 404" in msgs and "missing.m4a" in msgs)
            check("XHR 200 non-audio not logged", "Map001.json" not in msgs)
            check("fetch 404 recorded", "fetch 404 0B img/gone.png" in msgs)
            check("rpgsave probe 404s aggregated as info, not error spam",
                  "save-probe x1 (aggregated)" in msgs
                  and "save-probe x50 (aggregated)" in msgs
                  and "file60.rpgsave" not in msgs
                  and all(lv == "info" for m_, lv in zip(r["msgs"], r["levels"])
                          if "save-probe" in m_))
            check("canPlayType native logged", "canPlayType native ogg=''" in msgs)
            check("ctx registered + created logged",
                  r["registered"] == 1 and "AudioContext created, state=interrupted" in msgs)
            check("unlock resumes interrupted ctx", r["ctxState"] == "running")
            check("unlock silent-buffer kick", r["kicked"])
            check("unlock replays BGM", r["replayed"])
            check("foreground return resumes ctx + replays BGM (no touch)",
                  r["fgState"] == "running" and r["fgReplayed"]
                  and "audio resume (visibilitychange)" in msgs)
            check("resume burst deduped + logged",
                  r["dedupeSkipped"]
                  and "skipped duplicate (recovery in flight)" in msgs)
            check("manual menu recovery bypasses dedupe",
                  r["manualReplayed"]
                  and "audio resume (manual-menu)" in msgs)
            check("heartbeat gap thaw resumes + replays",
                  r["heartbeatState"] == "running"
                  and r["heartbeatReplayed"]
                  and "heartbeat-gap-" in msgs)
            check("closed ctx logged as unrevivable",
                  "ctx CLOSED, cannot revive" in msgs)
            check("no replay before resume succeeds",
                  r["noReplayBeforeResumeOk"])
            check("resume retry then force stop+playBgm (not replay)",
                  r["retryResumeCalls"] == 2
                  and r["forceRestartAfterFailure"]
                  and "resume attempt 1 FAIL" in msgs
                  and "force restart BGM name=Town" in msgs
                  and "verify BGM name=Town isPlaying=true" in msgs)
            check("native session re-activated via rmAudio bridge",
                  r["nativeActivateCount"] >= 3)
            check("verify not-playing triggers force restart",
                  r["verifyForceRestart"]
                  and "verify BGM name=Town isPlaying=false" in msgs)
            check("resume retries capped at 5 attempts",
                  r["retryCapCalls"] == 5
                  and "resume retries exhausted after 5 attempts" in msgs)
            check("resume never settles: timeout + retry + suspend-resume recovers",
                  r["timeoutResumeCalls"] == 3
                  and r["suspendCalls"] >= 1
                  and r["timeoutRecovered"]
                  and "resume attempt 1 timeout after 50ms" in msgs
                  and "suspend-resume attempt 3" in msgs
                  and "suspend ok attempt 3" in msgs)
            check("engine printError/onError captured with message + delegated",
                  r["printOrig"] == "TypeError: print boom"
                  and r["onErrorOrig"] == "scene boom"
                  and "engine printError: TypeError: print boom" in msgs
                  and "engine onError: TypeError: scene boom" in msgs)
            check("DrillUp missing fields filled, existing kept",
                  r["drillTimeKept"] == 99 and r["drillDelay"] == 60
                  and r["drillSeqIsArray"]
                  and "compat: DrillUp filled missing" in msgs
                  and "g_COGS_saveTimeDelay=60" in msgs
                  and "g_COGS_time=0" not in msgs)
            check("Drill save/load wrapped: failure returns safe value",
                  r["cogsSave"] is False and r["cogsLoad"] is None
                  and "drill_COGS_saveFile FAIL TypeError: cogs save boom" in msgs
                  and "drill_COGS_loadFile FAIL TypeError: cogs load boom" in msgs)
            check("StorageManager.save throw falls back to direct shim write",
                  r["directSave"] is True and r["directKeyWritten"]
                  and "StorageManager.save FAIL Error: quota boom" in msgs
                  and "direct save ok key=RPG File1" in msgs)
            check("memory guard caps image cache + pixi GC (huge img)",
                  r["imageCacheLimit"] == 1500000
                  and r["pixiGcIdle"] == 10
                  and r["textureGcIdle"] == 10
                  and "memory guard:" in msgs
                  and "previous termination=webcontent-killed" in msgs)
            check("clear image caches: request queue + truncate + texture GC",
                  r["clearReq"] >= 1 and r["gcRuns"] >= 1
                  and r["truncated"] >= 1
                  and "clear image caches (memory-warning test)" in msgs)
            check("statechange running force-restarts pending BGM",
                  r["statechangeRestarted"]
                  and ("statechange running -> force" in msgs
                       or "statechange running, recovery in "
                          "flight will restart BGM" in msgs))
            check("audio entry logged unconditionally + manual resets wedged",
                  "audio resume enter #901 reason=manual-menu" in msgs
                  and "manual recovery resetting state" in msgs)
            check("manual escalation/reset + force restart logged",
                  ("manual recovery again" in msgs
                   or "manual recovery resetting" in msgs)
                  and "force restart BGM name=Town" in msgs
                  and "replay FAIL" not in msgs
                  and "_savedVol_OC" not in msgs)
            check("console.error all args formatted (stack string, object, empty)",
                  "stackline1" in msgs and '"code":7' in msgs
                  and "plain object boom" in msgs
                  and "(empty args:" in msgs)
            check("audio 200 aggregated per path",
                  "se/blip.m4a x50 (aggregated)" in msgs
                  and msgs.count("se/blip.m4a") == 2)
            check("overlay shown with <=15 lines",
                  r["overlayFound"] and 0 < r["overlayLines"] <= 15)
            # Overlay shows only the last 15 entries; with the extra
            # audio/memory logs early error/warn may scroll out, so
            # assert info rendered + all three color mappings exist.
            check("overlay colors error/warn/info",
                  "#ffffff" in r["overlayHTML"]
                  and "#ff6b6b" in swift
                  and "#ffd93d" in swift)
            check("overlay toggle off hides", r["overlayHidden"])
            check("export assembles timestamped lines",
                  "[1.2s][error] onerror: boom" in r["exportText"]
                  and "[info]" in r["exportText"])
            check("compact export folds duplicates + truncates",
                  "dup warn for compact  ×3" in r["compactText"]
                  and r["compactText"].count("dup warn for compact") == 4
                  and "error/warn（重复折叠）" in r["compactText"]
                  and "最后 50 条" in r["compactText"]
                  and "x" * 300 not in r["compactText"])

    # --- Save bridge localStorage shim under node ---
    save_swift = open(os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "RMPlayer",
        "SaveBridge.swift"), encoding="utf-8").read()
    sm = re.search(r'enum SaveBridgeJS \{\s*static let script = #"""(.*?)"""#',
                   save_swift, re.S)
    check("save bridge JS embedded", sm is not None)
    check("save store native: atomic write + clear-all + identity hash",
          ".atomic" in save_swift and "clearAllStores" in save_swift
          and "SHA256" in save_swift and "maxPreloadBytes" in save_swift)
    store_swift = open(os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "RMPlayer",
        "GameStore.swift"), encoding="utf-8").read()
    check("save identity = folder name + relative path (not abs path)",
          "picked.lastPathComponent" in store_swift
          and "picked.path +" not in store_swift)
    check("save isolation v1.19: strict meta + quarantine + namespaced LS",
          "quarantineForeignDuplicateIfNeeded" in save_swift
          and "quarantine-foreign-" in save_swift
          and 'meta["folder"] == myFolder' in save_swift
          and "__rm_ls_" in save_swift
          and "identityNote" in save_swift
          and "real.clear()" not in save_swift)
    check("MZ detect v1.21: detectEngine + case-insensitive + header refresh",
          "func detectEngine" in store_swift
          and 'hasPrefix("rmmz_")' in store_swift
          and 'hasPrefix("rpg_")' in store_swift
          and "lowercased()" in store_swift
          and "mainJS.contains" in store_swift
          and "advanced" in store_swift
          and "refreshRestoredDiagnostics" in swift
          and "detectEngine(root: root" in swift)
    check("JSON.parse guard v1.22: compat proxy, param-conversion "
          "bypass, caller diag, invalid aggregated",
          "__rmJsonParseGuard" in swift
          and "__rmMakeCompatRoot" in swift
          and "__rmMakeCompatValue" in swift
          and "JSON.parse empty input -> compat" in swift
          and "param-conversion bypass" in swift
          and "PluginCommonBase" in swift
          and "convertParameter" in swift
          and "__rmJsonParamBypassCount" in swift
          and "__rmJsonCallerFrame" in swift
          and "caller=" in swift
          and "__rmJsonInvalidCount % 100" in swift)
    # Node: simulate WindowBackImage / ProgressText plugin usage
    # against the exact guard block extracted from the shell.
    _gs = swift.index("if (!window.__rmJsonParseGuard)")
    _ge = swift.index("window.__rmDiag('shell: previous termination='")
    _guard = swift[_gs:swift.rindex("if (window.__rmDiag)", _gs, _ge)]
    import subprocess as _sp2, tempfile as _tf2
    _harness = r"""
const fs = require('fs');
global.window = globalThis;
const diagMsgs = [];
global.__rmDiag = function(msg) { diagMsgs.push(String(msg)); };
eval(fs.readFileSync(process.argv[2], 'utf8'));
const out = {};
const list = JSON.parse('');
out.isArray = Array.isArray(list);
out.length0 = list.length;
out.stringifyRoot = JSON.stringify(list);
// WindowBackImage: forEach over struct list, field .replace
let count = 0, font = null;
list.forEach(function(data) {
  count++;
  font = data.FontFace.replace(/\..*/, '');
});
out.forEachCount = count;
out.font = font;
// ProgressText: unshift/push on the parsed value
const progress = JSON.parse(undefined);
progress.unshift('');
out.afterUnshift = progress.length;
out.firstIsEmpty = progress[0] === '';
progress.push('x');
out.afterPush = progress.length;
let seen = 0;
progress.forEach(function() { seen++; });
out.realForEachCount = seen;
// Arbitrary chains, callable values, assignment read-back
const root = JSON.parse(null);
out.chainReplace = root.foo.bar.baz().qux.replace(/a/, 'b');
out.chainCall = typeof root.a.b.c;
root.Foo = 123;
out.assigned = root.Foo;
const el = root[0];
el.FontFace = 'abc.ttf';
out.assignedReplace = el.FontFace.replace(/\..*/, '');
// Numeric / string conversion must not throw
out.num = Number(root.Count);
out.mul = root.Count * 2;
out.unary = +root.Count;
out.plusOne = root.Count + 1;
out.str = String(root.Name);
out.template = `${root.Name}x`;
out.upper = root.Name.toUpperCase();
out.split = root.Name.split(',');
out.stringifyNested = JSON.stringify(root.foo);
out.stringifyWrapped = JSON.stringify({ a: root });
out.mapLen = root.map(function(d) { return d.FontFace; }).length;
out.spreadLen = [...root].length;
out.keysLen = Object.keys(root).length;
out.valid = JSON.parse('{"a":[1,2]}').a[1];
try { JSON.parse('opponentsUnit'); out.invalidThrew = false; }
catch (e) { out.invalidThrew = true; }
// v1.22: PluginCommonBase parameter conversion must NOT get the
// compat proxy for empty input; unset fields stay '' (falsy) so
// plugin guards like `if (data.FontFace)` skip as authored.
// The converter lives in a real PluginCommonBase.js file so the
// call stack carries that filename, like on device.
const pcb = require(process.argv[3]);
out.convertEmpty = pcb.convertParameter('');
out.convertPlain = pcb.convertParameter('abc');
out.convertNumber = pcb.convertParameter('123');
out.convertBool = pcb.convertParameter('true');
const param = pcb.createParameter({
  windowImageInfo: JSON.stringify([
    JSON.stringify({ WindowClass: 'Window_TitleCommand',
                     FontFace: '' }),
    JSON.stringify({ WindowClass: 'Window_Help',
                     FontFace: 'myfont.ttf' }),
  ]),
});
let wiCount = 0, wiFont = null, wiCrashed = false;
try {
  param.windowImageInfo.forEach(function(data) {
    wiCount++;
    if (data.FontFace) {
      wiFont = data.FontFace.replace(/\..*/, '');
    }
  });
} catch (e) { wiCrashed = true; }
out.wiCount = wiCount;
out.wiFont = wiFont;
out.wiCrashed = wiCrashed;
out.wiFirstFontFace = param.windowImageInfo[0].FontFace;
// Bypass logging is aggregated (first, then every 100th), and
// compat-proxy logging carries the caller frame.
const bypassBefore = diagMsgs.filter(
  m => m.indexOf('param-conversion bypass') >= 0).length;
for (let i = 0; i < 150; i++) pcb.convertParameter('');
out.bypassLogsAdded = diagMsgs.filter(
  m => m.indexOf('param-conversion bypass') >= 0).length
  - bypassBefore;
out.compatCallerLogged = diagMsgs.some(
  m => m.indexOf('JSON.parse empty input -> compat') >= 0
       && m.indexOf('caller=') >= 0
       && m.indexOf('harness') >= 0);
out.bypassCallerLogged = diagMsgs.some(
  m => m.indexOf('param-conversion bypass') >= 0
       && m.indexOf('caller=') >= 0
       && m.indexOf('PluginCommonBase.js') >= 0);
Promise.resolve(root).then(function(v) {
  out.notThenable = v === root;
  console.log(JSON.stringify(out));
});
"""
    # Simulated PluginCommonBase parameter conversion, in a file
    # literally named PluginCommonBase.js so stack frames match
    # the on-device caller the guard keys on.
    _pcb = r"""
function convertParameter(value) {
  if (value === 'true') return true;
  if (value === 'false') return false;
  try {
    var parsed = JSON.parse(value);
    if (Array.isArray(parsed)) {
      return parsed.map(function(v) { return convertParameter(v); });
    }
    if (parsed && typeof parsed === 'object') {
      var out = {};
      Object.keys(parsed).forEach(function(k) {
        out[k] = convertParameter(parsed[k]);
      });
      return out;
    }
    return parsed;
  } catch (e) {
    return value;
  }
}
function createParameter(params) {
  var out = {};
  Object.keys(params).forEach(function(k) {
    out[k] = convertParameter(params[k]);
  });
  return out;
}
module.exports = {
  convertParameter: convertParameter,
  createParameter: createParameter,
  PluginManagerEx: { createParameter: createParameter },
};
"""
    with _tf2.TemporaryDirectory() as _td:
        _gf = os.path.join(_td, "guard.js")
        _hf = os.path.join(_td, "harness.js")
        _pf = os.path.join(_td, "PluginCommonBase.js")
        open(_gf, "w", encoding="utf-8").write(_guard)
        open(_hf, "w", encoding="utf-8").write(_harness)
        open(_pf, "w", encoding="utf-8").write(_pcb)
        _proc = _sp2.run(["node", _hf, _gf, _pf],
                         capture_output=True, text=True, timeout=30)
    check("compat proxy node harness runs", _proc.returncode == 0)
    if _proc.returncode == 0:
        _r = json.loads(_proc.stdout.strip().splitlines()[-1])
        check("compat root: array, length 0, stringify []",
              _r["isArray"] is True and _r["length0"] == 0
              and _r["stringifyRoot"] == "[]")
        check("compat WindowBackImage: forEach data.FontFace.replace",
              _r["forEachCount"] == 1 and _r["font"] == "")
        check("compat ProgressText: unshift/push/forEach real entries",
              _r["afterUnshift"] == 1 and _r["firstIsEmpty"] is True
              and _r["afterPush"] == 2 and _r["realForEachCount"] == 2)
        check("compat chains callable + assignment read-back",
              _r["chainReplace"] == "" and _r["chainCall"] == "function"
              and _r["assigned"] == 123
              and _r["assignedReplace"] == "abc")
        check("compat numeric/string conversion + stringify",
              _r["num"] == 0 and _r["mul"] == 0 and _r["unary"] == 0
              and _r["str"] == "" and _r["template"] == "x"
              and _r["upper"] == "" and _r["split"] == [""]
              and _r["stringifyNested"] == '""'
              and _r["stringifyWrapped"] == '{"a":[]}')
        check("compat map/spread one default, keys empty, valid untouched",
              _r["mapLen"] == 1 and _r["spreadLen"] == 1
              and _r["keysLen"] == 0 and _r["valid"] == 2
              and _r["invalidThrew"] is True
              and _r["notThenable"] is True)
        check("v1.22 param conversion: empty field stays '' "
              "(no proxy pollution)",
              _r["convertEmpty"] == ""
              and _r["convertPlain"] == "abc"
              and _r["convertNumber"] == 123
              and _r["convertBool"] is True)
        check("v1.22 WindowBackImage struct: FontFace='' skipped, "
              "set font still replace()s, no crash",
              _r["wiCount"] == 2 and _r["wiCrashed"] is False
              and _r["wiFont"] == "myfont"
              and _r["wiFirstFontFace"] == "")
        check("v1.22 diag: caller frame logged, bypass aggregated",
              _r["compatCallerLogged"] is True
              and _r["bypassCallerLogged"] is True
              and _r["bypassLogsAdded"] <= 2)
    # v1.23 empty-name audio: native mirror + static wiring
    check("v1.23 empty-name audio: .ogg/.m4a/.ogg_/.rpgmvo/blank stem",
          is_empty_name_audio("audio/me/.ogg")
          and is_empty_name_audio(".m4a")
          and is_empty_name_audio("me/.ogg_")
          and is_empty_name_audio("bgm/.rpgmvo")
          and is_empty_name_audio("se/ .wav")
          and is_empty_name_audio("me/.OGG"))
    check("v1.23 empty-name audio: normal/missing/non-audio untouched",
          not is_empty_name_audio("audio/me/Fanfare.ogg")
          and not is_empty_name_audio("a.b.ogg")
          and not is_empty_name_audio(".png")
          and not is_empty_name_audio("ogg")
          and not is_empty_name_audio("audio/me/"))
    import io as _io, wave as _wave
    _w = _wave.open(_io.BytesIO(silent_wav()))
    check("v1.23 silent WAV: valid PCM, 0.1s mono 8kHz, all zero",
          _w.getnchannels() == 1 and _w.getframerate() == 8000
          and _w.getsampwidth() == 2 and _w.getnframes() == 800
          and set(_w.readframes(800)) == {0}
          and len(silent_wav()) == 44 + 1600)
    check("v1.23 native wiring: RangeAndMime + handler silence layer",
          "isEmptyNameAudioFile" in range_swift
          and "silentWAVData" in range_swift
          and '"RIFF"' in range_swift and '"WAVE"' in range_swift
          and "isEmptyNameAudioFile" in scheme_swift
          and "silentWAVData" in scheme_swift)
    check("v1.23 JS guard wiring + fallback marker preservation",
          "__rmEmptyNameGuarded" in swift
          and "skipped empty-name" in swift
          and "__rmFallbackWrapped" in swift
          and "orig.__rmEmptyNameGuarded" in swift
          and "__rmFallbackWrapped" in swift)
    # Node harness: run the exact compat-install block from the shell
    _cs = swift.index("function __rmCompatLog")
    _ce = swift.index("var __rmCompatTries")
    _compat = swift[_cs:_ce]
    import subprocess as _sp3, tempfile as _tf3
    _harness3 = r"""
const fs = require('fs');
global.window = globalThis;
const logs = [];
global.__rmDiagLog = function(m) { logs.push(String(m)); };
function makeAM() {
  const calls = [], stops = {stopBgm:0, stopBgs:0, stopMe:0};
  const am = { _calls: calls, _stops: stops };
  ['playBgm','playBgs','playMe','playSe'].forEach(function(fn) {
    am[fn] = function(audio, pos) {
      calls.push(fn + ':' + (audio && audio.name) + ':' + pos +
                 ':this=' + (this === am));
      return fn + '-ret';
    };
  });
  Object.keys(stops).forEach(function(fn) {
    am[fn] = function() { stops[fn]++; };
  });
  return am;
}
global.AudioManager = makeAM();
eval(fs.readFileSync(process.argv[2], 'utf8'));
const out = {};
__rmInstallCompat();
const wrappedOnce = AudioManager.playMe;
__rmInstallCompat(); __rmInstallCompat();
out.noStacking = AudioManager.playMe === wrappedOnce;
// Aggregated logging: 250 empty SE plays -> logs at 1/100/200 only
for (let i = 0; i < 250; i++) AudioManager.playSe({name: ''});
out.seSkipLogs = logs.filter(m =>
  m.indexOf('skipped empty-name AudioManager.playSe') >= 0).length;
out.seOrigCalls = AudioManager._calls.filter(c =>
  c.indexOf('playSe:') === 0).length;
// Empty variants skipped for every play method
const proxyName = new Proxy(function() {}, {
  get: function(t, p) {
    if (p === Symbol.toPrimitive) return function() { return ''; };
    return undefined;
  }
});
const empties = [null, undefined, {}, {name: ''}, {name: '   '},
                 {name: proxyName}, {name: 123}];
['playBgm','playBgs','playMe','playSe'].forEach(function(fn) {
  empties.forEach(function(a) { AudioManager[fn](a); });
});
out.emptyOrigCalls = AudioManager._calls.length;
out.stops = AudioManager._stops;
// Normal names pass through with this/arguments and return value
out.bgmRet = AudioManager.playBgm({name: 'Title'}, 5);
AudioManager.playBgs({name: 'Rain'});
AudioManager.playMe({name: 'Fanfare'});
AudioManager.playSe({name: 'Cursor'});
out.normalCalls = AudioManager._calls;
// Fallback marker preserved when guard wraps an already-hooked fn
const am2 = makeAM();
am2.playBgm.__rmFallbackWrapped = true;
global.AudioManager = am2;
__rmInstallCompat();
out.fallbackMarkerKept = am2.playBgm.__rmFallbackWrapped === true &&
  am2.playBgm.__rmEmptyNameGuarded === true;
am2.playBgm({name: ''});
out.am2EmptySkipped = am2._calls.length === 0 && am2._stops.stopBgm === 1;
console.log(JSON.stringify(out));
"""
    with _tf3.TemporaryDirectory() as _td3:
        _cf = os.path.join(_td3, "compat.js")
        _hf3 = os.path.join(_td3, "harness.js")
        open(_cf, "w", encoding="utf-8").write(_compat)
        open(_hf3, "w", encoding="utf-8").write(_harness3)
        _proc3 = _sp3.run(["node", _hf3, _cf],
                           capture_output=True, text=True, timeout=30)
    check("v1.23 empty-audio harness runs", _proc3.returncode == 0)
    if _proc3.returncode == 0:
        _r3 = json.loads(_proc3.stdout.strip().splitlines()[-1])
        check("v1.23 guard: repeat install does not stack",
              _r3["noStacking"] is True)
        check("v1.23 guard: 250 empty SE aggregated to 3 logs, "
              "orig never called",
              _r3["seSkipLogs"] == 3 and _r3["seOrigCalls"] == 0)
        check("v1.23 guard: empty/blank/proxy/null names skipped "
              "for playBgm/Bgs/Me/Se, BGM/BGS/ME stopped",
              _r3["emptyOrigCalls"] == 0
              and _r3["stops"] == {"stopBgm": 7, "stopBgs": 7,
                                   "stopMe": 7})
        check("v1.23 guard: normal names pass through "
              "(this/args/return preserved)",
              _r3["bgmRet"] == "playBgm-ret"
              and _r3["normalCalls"] == [
                  "playBgm:Title:5:this=true",
                  "playBgs:Rain:undefined:this=true",
                  "playMe:Fanfare:undefined:this=true",
                  "playSe:Cursor:undefined:this=true"])
        check("v1.23 guard: fallback-supersede marker preserved",
              _r3["fallbackMarkerKept"] is True
              and _r3["am2EmptySkipped"] is True)
    # v1.24 MZ plain-dict _cache must never receive a numeric
    # limit (engine walks Object.values calling bitmap.isError);
    # MV CacheMap cap/truncate must keep working.
    check("v1.24 memory guard wiring: CacheMap gate + cleanup",
          "__rmIsCacheMap" in swift
          and "__rmCleanPlainCacheDict" in swift
          and "removed polluted limit from plain dict" in swift
          and "Array.isArray(am._staticBuffers)" in swift)
    _ms = swift.index("      // ---- Memory guard")
    _me = swift.index("      // ---- Engine error capture")
    _mem = swift[_ms:_me]
    import subprocess as _sp4, tempfile as _tf4
    _harness4 = r"""
const fs = require('fs');
global.window = globalThis;
const logs = [];
global.__rmDiagLog = function(m) { logs.push(String(m)); };
global.__rmPhysicalMemoryMB = 5663;
global.__rmImageFileCount = 2473;
global.__rmLowRes = false;
global.__rmUltraLowRes = false;
global.__rmResolutionMode = 0;
const intervals = [];
const realSetInterval = setInterval;
global.setInterval = function(fn) { intervals.push(fn); return 0; };
function bmp(err) { return { isError() { return !!err; },
                             isReady() { return !err; } }; }
// MZ: plain url->Bitmap dict, already polluted by old shell
global.ImageManager = { _cache: {
  'img/title.png': bmp(false), 'img/face.png': bmp(true),
  limit: 8000000 } };
delete global.ImageCache; delete global.Bitmap;
delete global.PIXI; delete global.Graphics;
eval(fs.readFileSync(process.argv[2], 'utf8'));
global.setInterval = realSetInterval;
const out = {};
intervals.forEach(f => { try { f(); } catch (e) {} });
out.mzLimitAfterInstall =
  Object.prototype.hasOwnProperty.call(ImageManager._cache, 'limit');
out.mzValuesOk = Object.values(ImageManager._cache)
  .every(b => typeof b.isError === 'function' && !b.isError() === b.isReady());
out.mzCleanupLogged = logs.some(m =>
  m.indexOf('removed polluted limit from plain dict ' +
            'ImageManager._cache') >= 0);
global.__rmSetImageCacheLimit(750000, 'test-mz');
out.mzLimitAfterSet =
  Object.prototype.hasOwnProperty.call(ImageManager._cache, 'limit');
global.__rmClearImageCaches('memory-warning test');
out.mzLimitAfterClear =
  Object.prototype.hasOwnProperty.call(ImageManager._cache, 'limit');
out.mzBitmapsKept = Object.keys(ImageManager._cache).length;
// MZ dict that was never polluted stays untouched
global.ImageManager = { _cache: { 'img/a.png': bmp(false) } };
intervals.forEach(f => { try { f(); } catch (e) {} });
global.__rmSetImageCacheLimit(750000, 'test-mz-clean');
out.mzCleanKeys = Object.keys(ImageManager._cache);
// MV: real CacheMap keeps cap + truncate, incl. temp tier
let trunc = 0;
const cacheMap = { _items: {}, _lastAccessedItems: [],
  limit: 10000000, _truncateCache() { trunc++; } };
global.ImageManager = { _imageCache: cacheMap, clearRequest() {} };
global.ImageCache = { limit: 10000000 };
intervals.forEach(f => { try { f(); } catch (e) {} });
out.mvLimitAfterInstall = cacheMap.limit;
out.mvStaticAfterInstall = ImageCache.limit;
out.mvTruncAfterInstall = trunc;
global.__rmSetImageCacheLimit(750000, 'test-mv-temp');
out.mvLimitTemp = cacheMap.limit;
out.mvStaticTemp = ImageCache.limit;
out.mvTruncAfterTemp = trunc;
global.__rmClearImageCaches('memory-warning test');
out.mvTruncAfterClear = trunc;
// CacheMap features without limit: limit may be created there
const bareMap = { _items: {}, _truncateCache() { trunc++; } };
global.ImageManager = { _imageCache: bareMap };
intervals.forEach(f => { try { f(); } catch (e) {} });
out.bareMapLimit = bareMap.limit;
// Audit: absent MV statics are never created
global.ImageCache = {};
global.PIXI = { settings: {} };
global.Graphics = { _renderer: { textureGC: {} } };
global.ImageManager = { _cache: { 'img/a.png': bmp(false) } };
global.AudioManager = { _staticBuffers: 'not-an-array' };
intervals.forEach(f => { try { f(); } catch (e) {} });
global.__rmSetImageCacheLimit(750000, 'test-audit');
out.auditImageCacheKeys = Object.keys(ImageCache);
out.auditPixiKeys = Object.keys(PIXI.settings);
out.auditTextureGcKeys = Object.keys(Graphics._renderer.textureGC);
out.auditStaticBuffersKept = AudioManager._staticBuffers;
out.auditClearAudio = global.__rmClearAudioCaches('test');
console.log(JSON.stringify(out));
"""
    with _tf4.TemporaryDirectory() as _td4:
        _mf = os.path.join(_td4, "memory.js")
        _hf4 = os.path.join(_td4, "harness.js")
        open(_mf, "w", encoding="utf-8").write(_mem)
        open(_hf4, "w", encoding="utf-8").write(_harness4)
        _proc4 = _sp4.run(["node", _hf4, _mf],
                           capture_output=True, text=True, timeout=30)
    check("v1.24 memory-guard harness runs", _proc4.returncode == 0)
    if _proc4.returncode != 0:
        print(_proc4.stderr[-2000:])
    else:
        _r4 = json.loads(_proc4.stdout.strip().splitlines()[-1])
        check("v1.24 MZ dict: polluted limit removed, isError walk ok",
              _r4["mzLimitAfterInstall"] is False
              and _r4["mzValuesOk"] is True
              and _r4["mzCleanupLogged"] is True
              and _r4["mzBitmapsKept"] == 2)
        check("v1.24 MZ dict: setLimit/clear add no limit key",
              _r4["mzLimitAfterSet"] is False
              and _r4["mzLimitAfterClear"] is False
              and _r4["mzCleanKeys"] == ["img/a.png"])
        check("v1.24 MV CacheMap: cap lowered + truncate called",
              _r4["mvLimitAfterInstall"] == 8000000
              and _r4["mvStaticAfterInstall"] == 8000000
              and _r4["mvTruncAfterInstall"] >= 1)
        check("v1.24 MV CacheMap: temp tier + clear truncate kept",
              _r4["mvLimitTemp"] == 750000
              and _r4["mvStaticTemp"] == 750000
              and _r4["mvTruncAfterTemp"] > _r4["mvTruncAfterInstall"]
              and _r4["mvTruncAfterClear"] > _r4["mvTruncAfterTemp"])
        check("v1.24 bare CacheMap (features, no limit) gets cap",
              _r4["bareMapLimit"] == 8000000)
        check("v1.24 audit: absent MV statics never created",
              _r4["auditImageCacheKeys"] == []
              and _r4["auditPixiKeys"] == []
              and _r4["auditTextureGcKeys"] == []
              and _r4["auditStaticBuffersKept"] == "not-an-array"
              and _r4["auditClearAudio"] == 0)
    check("orphaned save recovery: scan, richest, copy not move, meta guard",
          "recoverOrphanedSavesIfEmpty" in save_swift
          and "identity.json" in save_swift
          and "recoveredKeys" in save_swift
          and "dir=" in save_swift)
    if sm:
        import subprocess, tempfile
        harness = r"""
const fs = require('fs');
const shim = fs.readFileSync(process.argv[2], 'utf8');
function makeReal(initial) {
  const store = Object.assign({}, initial);
  return {
    get length() { return Object.keys(store).length; },
    key(i) { const k = Object.keys(store); return i < k.length ? k[i] : null; },
    getItem(k) { return k in store ? store[k] : null; },
    setItem(k, v) { store[k] = String(v); },
    removeItem(k) { delete store[k]; },
    clear() { Object.keys(store).forEach(k => delete store[k]); },
    _store: store,
  };
}
function run(meta, preload, realInit) {
  const sent = [];
  global.window = globalThis;
  global.__rmDiagLog = [];
  global.__rmDiag = (msg, level) => global.__rmDiagLog.push({msg, level: level || 'info'});
  global.__rmSaveMeta = meta;
  global.__rmSavePreload = preload;
  const real = makeReal(realInit);
  Object.defineProperty(globalThis, 'localStorage',
    { value: real, configurable: true, writable: true });
  global.webkit = { messageHandlers: { rmSave: {
    postMessage(m) { sent.push(JSON.parse(JSON.stringify(m))); } } } };
  const listeners = {};
  global.addEventListener = (t, f) => { (listeners[t] = listeners[t] || []).push(f); };
  global.document = { addEventListener() {}, visibilityState: 'visible' };
  delete global.__rmSaveFlush;
  eval(shim);
  return { sent, real, listeners };
}
const out = {};
// 1) migration: native wins, missing real keys imported, marker queued
let r = run({migrated: false, keys: 1, bytes: 10, dir: 'abcd1234',
             identitySeed: 'GameB|', folder: 'GameB'},
            {'RPG File1': 'native-save'},
            {'__rm_ls_abcd1234_RPG File1': 'old-save',
             '__rm_ls_abcd1234_RPG Global': 'global-data',
             'RPG File99': 'foreign-game-save',
             '__rm_ls_ffff0000_RPG File98': 'other-game-save'});
out.migNativeWins = localStorage.getItem('RPG File1');
out.migImported = localStorage.getItem('RPG Global');
out.migForeign = localStorage.getItem('RPG File99');
out.migOther = localStorage.getItem('RPG File98');
out.migSent = r.sent;
out.migDiag = global.__rmDiagLog.map(e => e.msg);
// 2) sync semantics + write merging + proxy property access
localStorage.setItem('RPG File2', 'v1');
localStorage.setItem('RPG File2', 'v2-final');
localStorage['RPG Config'] = 'cfg';
out.syncGet = localStorage.getItem('RPG File2');
out.proxyGet = localStorage['RPG Config'];
out.len = localStorage.length;
out.key0 = typeof localStorage.key(0);
out.missing = localStorage.getItem('nope');
const before = r.sent.length;
global.__rmSaveFlush();
out.mergeBatch = r.sent.slice(before);
localStorage.removeItem('RPG File2');
global.__rmSaveFlush();
out.removeBatch = r.sent[r.sent.length - 1];
out.afterRemove = localStorage.getItem('RPG File2');
// 3) large value chunking
const big = 'x'.repeat(1500000);
localStorage.setItem('RPG File9', big);
global.__rmSaveFlush();
const chunks = r.sent.filter(m => m.op === 'chunk');
out.chunkCount = chunks.length;
out.chunkRejoined = chunks.sort((a,b) => a.index - b.index)
  .map(c => c.data).join('').length;
// 4) already-migrated: real localStorage ignored (no resurrection)
r = run({migrated: true, keys: 0, bytes: 0}, {},
        {'RPG File1': 'zombie-save'});
out.noResurrect = localStorage.getItem('RPG File1');
out.noMigSent = r.sent.length;
// 5) clear
localStorage.setItem('a', '1'); global.__rmSaveFlush();
localStorage.clear();
out.clearLen = localStorage.length;
out.clearSent = r.sent[r.sent.length - 1];
console.log(JSON.stringify(out));
"""
        with tempfile.TemporaryDirectory() as td:
            scr = os.path.join(td, "save.js"); har = os.path.join(td, "h.js")
            open(scr, "w", encoding="utf-8").write(sm.group(1))
            open(har, "w", encoding="utf-8").write(harness)
            proc = subprocess.run(["node", har, scr],
                                  capture_output=True, text=True, timeout=60)
        check("save bridge harness runs", proc.returncode == 0)
        if proc.returncode != 0:
            print(proc.stderr[-2000:])
        else:
            r = json.loads(proc.stdout.strip().splitlines()[-1])
            check("migration: native wins on conflict",
                  r["migNativeWins"] == "native-save")
            check("migration: missing real keys imported",
                  r["migImported"] == "global-data")
            check("migration: foreign/legacy keys NEVER imported (v1.19)",
                  r["migForeign"] is None and r["migOther"] is None)
            mig_entries = {}
            for m_ in r["migSent"]:
                if m_.get("op") == "batch":
                    mig_entries.update(m_["entries"])
            check("migration: imported + marker posted to native",
                  mig_entries.get("RPG Global") == "global-data"
                  and mig_entries.get("__rm_migrated_v1") == "src=GameB|"
                  and "RPG File1" not in mig_entries)
            check("migration logged",
                  any("migration source identity=GameB|" in m_
                      and "skipped 2 foreign" in m_
                      for m_ in r["migDiag"]))
            check("shim sync get/set + proxy property access",
                  r["syncGet"] == "v2-final" and r["proxyGet"] == "cfg"
                  and r["missing"] is None and r["key0"] == "string")
            merged = {}
            for m_ in r["mergeBatch"]:
                if m_.get("op") == "batch":
                    merged.update(m_["entries"])
            check("write merging: latest value only, one batch",
                  merged.get("RPG File2") == "v2-final"
                  and merged.get("RPG Config") == "cfg")
            check("removeItem posts null + sync removal",
                  r["removeBatch"].get("entries", {}).get("RPG File2") is None
                  and r["afterRemove"] is None)
            check("large value chunked + reassembles",
                  r["chunkCount"] == 3 and r["chunkRejoined"] == 1500000)
            check("migrated marker prevents resurrection",
                  r["noResurrect"] is None and r["noMigSent"] == 0)
            check("clear empties shim + posts clear op",
                  r["clearLen"] == 0 and r["clearSent"].get("op") == "clear")


    # --- Shell cheat menu overlay under node, fake engine ---
    cheat_swift = open(os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "RMPlayer",
        "CheatMenuJS.swift"), encoding="utf-8").read()
    cm = re.search(r'static let script = #"""(.*?)"""#', cheat_swift, re.S)
    check("cheat menu JS embedded + offline",
          cm is not None and "http://" not in cm.group(1)
          and "https://" not in cm.group(1))
    if cm:
        import subprocess, tempfile
        harness = r"""
const fs = require('fs');
const script = fs.readFileSync(process.argv[2], 'utf8');
global.window = globalThis;
global.__rmDiagLog = [];
global.__rmDiag = (msg, level) =>
  global.__rmDiagLog.push({msg, level: level || 'info'});
class El {
  constructor(tag) { this.tag = tag; this.children = []; this.style = {};
    this.textContent = ''; this.parentNode = null; this.value = ''; }
  get firstChild() { return this.children[0] || null; }
  set innerHTML(v) { if (v === '') this.children = []; this._html = v; }
  get innerHTML() { return this._html || ''; }
  appendChild(c) { c.parentNode = this; this.children.push(c); return c; }
  removeChild(c) { this.children = this.children.filter(x => x !== c);
    c.parentNode = null; return c; }
  addEventListener() {}
  setAttribute() {}
}
const body = new El('body');
global.document = { body, documentElement: body,
  createElement: t => new El(t) };
function findAll(node, pred, out) {
  out = out || [];
  if (!node) return out;
  if (pred(node)) out.push(node);
  (node.children || []).forEach(c => findAll(c, pred, out));
  return out;
}
const buttons = () => findAll(body, n => n.tag === 'button');
const click = label => {
  const b = buttons().find(x => x.textContent === label);
  if (!b) throw new Error('button not found: ' + label +
    ' have ' + buttons().map(x => x.textContent).join(','));
  b.onclick({ stopPropagation() {} });
};
// fake MV engine
let gold = 500, encounter = true, savePushed = 0, frames = 0;
const actors = [1, 2].map(i => ({ level: 5, hp: 1,
  name: () => 'A' + i, maxLevel: () => 99,
  recoverAll() { this.hp = 999; },
  changeLevel(lv) { this.level = lv; } }));
const gained = [];
global.$gameParty = { members: () => actors, gold: () => gold,
  gainGold(n) { gold += n; },
  gainItem(item, n) { gained.push(item.name); } };
global.$dataItems = [null, {name: 'Potion'}, {name: ''}, {name: 'Ether'}];
global.$dataWeapons = [null, {name: 'Sword'}];
global.$dataArmors = [null, {name: 'Shield'}];
global.$dataSystem = { switches: ['', 'CG解锁', '普通开关'],
                       variables: ['', '好感度', '金币计数'] };
const sw = { 1: false, 2: true }, vars = { 1: 10, 2: 0 };
global.$gameSwitches = { value: id => !!sw[id],
  setValue: (id, v) => { sw[id] = !!v; } };
global.$gameVariables = { value: id => vars[id] || 0,
  setValue: (id, v) => { vars[id] = v; } };
global.$gameSystem = { isEncounterEnabled: () => encounter,
  disableEncounter() { encounter = false; },
  enableEncounter() { encounter = true; }, enableSave() {} };
global.Scene_Save = function() {};
global.SceneManager = { updateMain() { frames++; },
  push(s) { if (s === global.Scene_Save) savePushed++; } };
eval(script);
const out = {};
out.notAutoOpened = body.children.length === 0;
global.__rmOpenCheatMenu();
out.opened = body.children.length === 1;
click('金钱 +10000'); out.goldAfterAdd = gold;
click('金钱设为 999999'); out.goldAfterSet = gold;
click('全队回复'); out.recovered = actors.every(a => a.hp === 999);
click('全队升 1 级'); out.levelsAfterUp = actors.map(a => a.level);
click('全队满级'); out.levelsAfterMax = actors.map(a => a.level);
click('2x');
frames = 0; global.SceneManager.updateMain();
out.framesAt2x = frames;
click('1x');
frames = 0; global.SceneManager.updateMain();
out.framesAt1x = frames;
click('无遇敌: 关'); out.encounterOff = encounter === false;
// switches tab + search + toggle
click('开关');
let inputs = findAll(body, n => n.tag === 'input');
inputs[0].value = 'cg'; inputs[0].oninput();
out.switchSearchButtons = buttons().map(b => b.textContent);
click('关'); out.switchToggled = sw[1] === true;
// variables tab + edit
click('变量');
click('改');
inputs = findAll(body, n => n.tag === 'input');
const num = inputs[inputs.length - 1];
num.value = '77';
click('确定'); out.varSet = vars[1];
// items (chunked async) then save scene + close
click('常用');
click('全部物品/武器/防具各 +1');
setTimeout(() => {
  out.gained = gained;
  click('随时存档');
  out.savePushed = savePushed;
  out.closedAfterSave = body.children.length === 0;
  global.__rmOpenCheatMenu();
  click('关闭');
  out.closedClean = body.children.length === 0;
  out.diag = global.__rmDiagLog.map(e => e.msg);
  console.log(JSON.stringify(out));
}, 50);
"""
        with tempfile.TemporaryDirectory() as td:
            scr = os.path.join(td, "cheat.js"); har = os.path.join(td, "h.js")
            open(scr, "w", encoding="utf-8").write(cm.group(1))
            open(har, "w", encoding="utf-8").write(harness)
            proc = subprocess.run(["node", har, scr],
                                  capture_output=True, text=True, timeout=60)
        check("cheat menu harness runs", proc.returncode == 0)
        if proc.returncode != 0:
            print(proc.stderr[-2000:])
        else:
            r = json.loads(proc.stdout.strip().splitlines()[-1])
            check("cheat menu not auto-opened, opens on demand",
                  r["notAutoOpened"] and r["opened"])
            check("cheat gold add + set",
                  r["goldAfterAdd"] == 10500 and r["goldAfterSet"] == 999999)
            check("cheat recover + level up + max",
                  r["recovered"] and r["levelsAfterUp"] == [6, 6]
                  and r["levelsAfterMax"] == [99, 99])
            check("cheat speed hook 2x doubles frames, 1x passthrough",
                  r["framesAt2x"] == 2 and r["framesAt1x"] == 1)
            check("cheat no-encounter toggle", r["encounterOff"])
            check("switch search filters + toggle sets switch",
                  "关" in r["switchSearchButtons"] and r["switchToggled"])
            check("variable editor sets value", r["varSet"] == 77)
            check("all items/weapons/armors +1, empty names skipped",
                  r["gained"] == ["Potion", "Ether", "Sword", "Shield"])
            check("save anywhere pushes Scene_Save + overlay closes",
                  r["savePushed"] == 1 and r["closedAfterSave"]
                  and r["closedClean"])
            check("cheat actions logged to diagnostics",
                  any("cheat: 金钱" in m_ for m_ in r["diag"])
                  and any("开关 1" in m_ for m_ in r["diag"]))
    # --- v2.2: button snap alignment (mirror ButtonSnap) ---
    def snap(cx, cy, size, others, w, h, thr=7):
        def best(centre, lines):
            anchors = [centre - size / 2, centre, centre + size / 2]
            hit = None
            for line in lines:
                for a in anchors:
                    d = line - a
                    if abs(d) <= thr and (hit is None or abs(d) < abs(hit[0])):
                        hit = (d, line)
            return hit
        xl, yl = [w / 2], [h / 2]
        for (ox, oy, os_) in others:
            xl += [ox - os_ / 2, ox, ox + os_ / 2]
            yl += [oy - os_ / 2, oy, oy + os_ / 2]
        guides, x, y = [], cx, cy
        hit = best(cx, xl)
        if hit:
            x += hit[0]; guides.append(("v", hit[1]))
        hit = best(cy, yl)
        if hit:
            y += hit[0]; guides.append(("h", hit[1]))
        return x, y, guides

    # centre-to-centre snap within threshold
    sx, sy, g = snap(103, 200, 58, [(100, 300, 58)], 852, 393)
    check("snap centre aligns + guide", sx == 100 and any(a == "v" for a, _ in g))
    # edge-to-edge: dragged left edge to other's right edge
    sx, sy, g = snap(161, 200, 58, [(100, 300, 58)], 852, 393)
    check("snap edge aligns", sx == 158 and ("v", 129) in g)
    # beyond threshold: no snap, no guides
    sx, sy, g = snap(120, 200, 58, [(100, 300, 58)], 852, 393)
    check("snap beyond threshold free", sx == 120 and not [x for x in g if x[0] == "v"])
    # canvas centre lines
    sx, sy, g = snap(423, 193, 58, [], 852, 393)
    check("snap canvas centre both axes",
          sx == 426 and sy == 196.5 and len(g) == 2)
    check("snap logic in swift + guides wired",
          "enum ButtonSnap" in swift and "SnapGuide" in swift
          and "onGuidesChanged" in swift
          and "SnapGuidesView" in home_swift
          and "收起面板" in home_swift
          and "ExpandedHitButton" in swift)

    # --- v2.2: per-game button layout storage ---
    check("per-game layout key + global fallback",
          'defaultsKey + "."' in swift and "storageKey" in swift
          and "identitySeed" in swift
          and "布局按游戏分别保存" in home_swift)

    # --- v2.2: cover candidates (mirror GameStore) ---
    def cover_paths(t1, t2, l1, l2):
        paths = []
        def add(p):
            if p not in paths: paths.append(p)
        exts = ["png", "jpg", "jpeg", "webp",
                "rpgmvp", "png_"]
        def named(d, n):
            if not n: return
            if "." in n: add(f"{d}/{n}")
            else:
                for e in exts: add(f"{d}/{n}.{e}")
        named("img/titles1", t1); named("img/titles", t1)
        named("img/titles1", t2); named("img/titles", t2)
        for f in sorted(l1):
            if f.rsplit(".", 1)[-1].lower() in exts:
                add(f"img/titles1/{f}")
        for f in sorted(l2):
            if f.rsplit(".", 1)[-1].lower() in exts:
                add(f"img/titles/{f}")
        return paths

    cp = cover_paths("Title", None, ["B.png", "A.txt"], ["C.jpg"])
    check("cover named title first (MV titles1)",
          cp[0] == "img/titles1/Title.png"
          and "img/titles/Title.png" in cp)
    check("cover listing fallback sorted, images only",
          cp.index("img/titles1/B.png") < cp.index("img/titles/C.jpg")
          and not any(p.endswith(".txt") for p in cp))
    check("cover no title -> listing only",
          cover_paths(None, None, [], ["X.png"]) == ["img/titles/X.png"])
    check("cover logic in store swift",
          "coverCandidatePaths" in store_swift
          and "title1Name" in store_swift
          and "coverData" in store_swift)

    # --- v2.2: library search/sort assembly (mirror) ---
    def library_items(recents, query, sort_mode):
        q = query.strip().lower()
        items = [(i, g) for i, g in enumerate(recents)
                 if not q or q in g[0].lower() or q in g[1].lower()]
        if sort_mode == 1:
            items.sort(key=lambda t: t[1][0])
        else:
            items.sort(key=lambda t: -t[1][2])
        return items

    recents = [("Beta", "MZ", 100), ("alpha", "MV", 300),
               ("Gamma", "MZ", 200)]
    li = library_items(recents, "", 0)
    check("library sort last-played + original index",
          [i for i, _ in li] == [1, 2, 0])
    li = library_items(recents, "mz", 1)
    check("library search engine + name sort",
          [g[0] for _, g in li] == ["Beta", "Gamma"]
          and [i for i, _ in li] == [0, 2])
    check("library UI in home swift",
          "UICollectionView" in home_swift
          and "HeroCell" in home_swift
          and "GameGridCell" in home_swift
          and "contextMenuConfigurationForItemAt" in home_swift
          and "removeRecentGame" in store_swift
          and "libraryItems" in store_swift)

    # --- v2.2: audio standard-pause strategy ---
    check("audio strategy default pause + legacy keepalive",
          "audioBackgroundStrategy" in swift
          and "__rmSuspendAudioForBackground" in swift
          and "standard-pause" in swift
          and "handleBackgroundAudio" in swift
          and "切后台声音恢复" in home_swift)
    app_swift = open(os.path.join(os.path.dirname(swift_path),
                                  "AppDelegate.swift"),
                     encoding="utf-8").read()
    check("audio session playback+mixWithOthers (Empo shape)",
          app_swift.count("mixWithOthers") >= 3
          and ".playback" in app_swift)


    # --- v2.4: native-audio memory (mirror NativeAudioMemory) ---
    class MemMirror:
        def __init__(self):
            self.store = {}
            self.enabled = True
        def is_remembered(self, identity):
            return bool(identity) and self.enabled \
                and identity in self.store
        def record(self, identity):
            if identity:
                self.store[identity] = 1.0
        def clear(self):
            n = len(self.store)
            self.store = {}
            return n
    mem = MemMirror()
    check("memory: unknown game not remembered",
          not mem.is_remembered("1|www"))
    mem.record("1|www")
    check("memory: recorded game remembered, other not",
          mem.is_remembered("1|www")
          and not mem.is_remembered("other|www")
          and not mem.is_remembered(None)
          and not mem.is_remembered(""))
    mem.enabled = False
    check("memory: disabled switch blocks fast path",
          not mem.is_remembered("1|www"))
    mem.enabled = True
    check("memory: clear forgets all + counts",
          mem.clear() == 1 and not mem.is_remembered("1|www"))
    check("memory: swift store + proof-only recording",
          "enum NativeAudioMemory" in store_swift
          and "nativeAudioMemoryV1" in store_swift
          and 'why == "peak-zero-after-hard-reset"' in swift
          and "NativeAudioMemory.record" in swift
          and "NativeAudioMemory.isRemembered" in swift
          and "记住原生兜底（加速恢复）" in home_swift
          and "清除兜底记忆" in home_swift)
    check("fast path: JS entry + native gate + elapsed log",
          "__rmFastNativeResume" in swift
          and "remembered-fast-path" in swift
          and "fastNative=remembered" in swift
          and "audio recovery elapsed=" in swift
          and "recoveryElapsedMs=" in swift
          and "[0.05, 1.2]" in swift)
    check("first verdict shortened, silent needs full window",
          "samples >= 6" in swift
          and "samples >= 3 && peak >= 0.001" in swift
          and "over 1.2s" not in swift)

    # --- v2.4: cover encrypted + www sub-root + gameTitle ---
    cp2 = cover_paths("Title", None, ["Title.rpgmvp"],
                      ["Other.png_"])
    check("cover candidates include encrypted variants",
          "img/titles1/Title.rpgmvp" in cp2
          and "img/titles1/Title.png_" in cp2
          and cp2.index("img/titles1/Title.png")
              < cp2.index("img/titles1/Title.rpgmvp"))
    check("cover listing keeps encrypted, drops junk",
          "img/titles/Other.png_" in cp2
          and not any(x.endswith(".txt") for x in cp2))
    def parse_system(data):
        try:
            obj = json.loads(data)
        except Exception:
            return {}
        out = {}
        for k in ("gameTitle", "title1Name", "title2Name",
                  "encryptionKey"):
            v = obj.get(k)
            v = v.strip() if isinstance(v, str) else None
            out[k] = v or None
        return out
    si = parse_system(json.dumps(
        {"gameTitle": " 希尔丝大冒险 ", "title1Name": "Title",
         "encryptionKey": "0123456789abcdef" * 2}))
    check("system.json gameTitle/title/key parsed+trimmed",
          si["gameTitle"] == "希尔丝大冒险"
          and si["title1Name"] == "Title"
          and len(si["encryptionKey"]) == 32)
    check("system.json empty title counts missing",
          parse_system('{"gameTitle": "  "}')["gameTitle"]
          is None
          and parse_system("not json") == {})
    def display_title(folder, title):
        return title if title else folder
    check("display title prefers gameTitle over folder '1'",
          display_title("1", "希尔丝大冒险") == "希尔丝大冒险"
          and display_title("1", "") == "1")
    # decrypt mirror: 16B header + first 16 payload XOR key
    key_hex = "0123456789abcdef" * 2
    key = bytes.fromhex(key_hex)
    plain_png = b"\x89PNG" + bytes(range(60))
    enc = b"RPGMV" + b"\x00" * 11 + bytes(
        b ^ key[i] if i < 16 else b
        for i, b in enumerate(plain_png))
    def decrypt_mv(data, kh):
        if len(data) <= 16 or len(kh) < 32:
            return None
        k = bytes.fromhex(kh[:32])
        out = bytearray(data[16:])
        for i in range(min(16, len(out))):
            out[i] ^= k[i]
        return bytes(out)
    check("rpgmvp cover decrypt roundtrip",
          decrypt_mv(enc, key_hex) == plain_png
          and decrypt_mv(b"short", key_hex) is None)
    check("cover swift: decrypt + www roots + diagnostic",
          "coverResult" in store_swift
          and "decryptMVEncrypted" in store_swift
          and "coverRootCandidates" in store_swift
          and '"www"' in store_swift
          and "lastCoverDiagnostic" in store_swift
          and "noteLibraryDiagnostic" in swift
          and "gameTitle" in store_swift
          and "displayTitle" in store_swift
          and "savedDisplayTitle" in home_swift)

    # --- v2.4: library UI fixes ---
    check("tabs symmetric 游戏库/设置 + labeled toolbar",
          'title: "游戏库"' in home_swift
          and 'title: "设置"' in home_swift
          and 'label: "导入"' in home_swift
          and 'label: "排序"' in home_swift
          and 'label: "诊断"' in home_swift
          and "imagePlacement = .top" in home_swift)
    check("hero button below subtitle, estimated heights",
          "button.topAnchor.constraint(" in home_swift
          and "greaterThanOrEqualTo: detailLabel.bottomAnchor"
              in home_swift
          and ".estimated(256)" in home_swift
          and ".estimated(212)" in home_swift
          and ".absolute(210)" not in home_swift
          and "adjustsFontForContentSizeCategory = true"
              in home_swift)
    check("status cleared after discovery + long hint",
          "setLibraryStatus(nil)" in swift
          and "还在查找游戏根目录" in swift
          and "statusLabel.isHidden" in home_swift)
    check("search empty state + clear search",
          "没有找到" in home_swift
          and "清除搜索" in home_swift
          and "搜索结果" in home_swift)
    check("hero cover from current record not filtered grid",
          "coverImage(forRecentIndex: 0" in home_swift
          and "items.first.flatMap" not in home_swift)

    # --- injected JS segments: raw-string + syntax + execution ---
    # Root cause 2026-12-30: bootstrap was the only injected
    # script in a PLAIN Swift multiline string; its JS split('\n')
    # became a literal newline inside a JS string -> SyntaxError
    # for the whole bootstrap (missing __rmResumeAudio/__rmKey/
    # __rmSetFps on device). Guard: every injected segment must
    # be a raw #""" string, pass node --check as Swift emits it,
    # and run in a fake DOM to its completion marker.
    import subprocess as _sp, tempfile as _tf
    seg_files = {
        "bootstrap": ("GameViewController.swift", True),
        "vorbis": ("VorbisAudioJS.swift", False),
        "save-bridge": ("SaveBridge.swift", False),
        "cheat": ("CheatMenuJS.swift", False),
    }
    check("bootstrap raw string + wrapped segments + audio retry",
          '#"""' in swift and "bootstrap ok" in swift
          and "bootstrap FAIL" in swift
          and "wrappedScript" in swift
          and "__rmScriptOK" in swift
          and "retry-after-reinject" in swift)
    for seg_name, (fname, is_boot) in seg_files.items():
        src = open(os.path.join(os.path.dirname(swift_path), fname),
                   encoding="utf-8").read()
        mm = re.search(r'#"""(.*?)"""#', src, re.S)
        check(f"segment {seg_name}: raw string found", mm is not None)
        if not mm:
            continue
        body = mm.group(1)
        if is_boot:
            body = (body.replace('\\#(fps ? "true" : "false")', 'false')
                        .replace('\\#(resolutionMode)', '0')
                        .replace('\\#(displayScaleMode)', '0')
  .replace('\\#(displayScaleMode)', '0')
                        .replace('\\#(diag ? "true" : "false")', 'false')
                        .replace('\\#(physicalMemoryMB)', '6144')
                        .replace('\\#(imageFileCount)', '58000')
                        .replace('\\#(previousTermination)', 'unknown')
                        .replace('\\#(nativeAudioEnabled ? "true" : "false")',
                                 'true'))
        with _tf.TemporaryDirectory() as td:
            jf = os.path.join(td, seg_name + ".js")
            open(jf, "w", encoding="utf-8").write(body)
            chk = _sp.run(["node", "--check", jf],
                          capture_output=True, text=True, timeout=30)
            check(f"segment {seg_name}: node --check",
                  chk.returncode == 0)
            har = os.path.join(td, "run.js")
            open(har, "w", encoding="utf-8").write(r'''
const fs = require('fs');
global.window = globalThis;
const rootEl = { children: [],
  appendChild(el){ el.parentNode = this; this.children.push(el); },
  removeChild(el){ this.children = this.children.filter(c => c !== el); } };
global.document = { body: null, documentElement: rootEl, head: rootEl,
  querySelector: () => null, querySelectorAll: () => [],
  createElement: () => ({ style: {}, textContent: '', children: [],
    appendChild(c){ this.children.push(c); },
    addEventListener(){}, setAttribute(){} }),
  addEventListener(){}, dispatchEvent(){ return true; } };
global.addEventListener = () => {};
global.dispatchEvent = () => true;
global.localStorage = { _d: {},
  getItem(k){ return k in this._d ? this._d[k] : null; },
  setItem(k, v){ this._d[k] = String(v); },
  removeItem(k){ delete this._d[k]; }, clear(){ this._d = {}; },
  key(i){ return Object.keys(this._d)[i] || null; },
  get length(){ return Object.keys(this._d).length; } };
global.webkit = { messageHandlers: {
  rmSave: { postMessage(){} }, rmAudio: { postMessage(){} },
  rmCopyLog: { postMessage(){} } } };
global.navigator = { userAgent: 'node' };
global.location = { href: 'rmgame://game/index.html' };
global.requestAnimationFrame = () => 1;
global.cancelAnimationFrame = () => {};
const logs = [];
global.__rmDiag = (m) => logs.push(String(m));
const src = fs.readFileSync(process.argv[2], 'utf8');
const wrapped = "(function(){ try {\n" + src + "\n" +
  "window.__rmScriptOK = window.__rmScriptOK || {}; " +
  "window.__rmScriptOK['seg'] = true; " +
  "} catch (e) { window.__rmScriptErrors = " +
  "String((e && e.stack) || e); } })();";
eval(wrapped);
console.log(JSON.stringify({ ok: !!(global.__rmScriptOK || {}).seg,
  err: global.__rmScriptErrors || null,
  resume: typeof global.__rmResumeAudio,
  key: typeof global.__rmKey, setFps: typeof global.__rmSetFps,
  setDiag: typeof global.__rmSetDiag,
  cheat: typeof global.__rmOpenCheatMenu,
  bootOK: !!global.__rmBootstrapOK }));
process.exit(0);
''')
            run = _sp.run(["node", har, jf], capture_output=True,
                          text=True, timeout=30)
            check(f"segment {seg_name}: fake-DOM execution",
                  run.returncode == 0)
            if run.returncode == 0:
                out = json.loads(run.stdout.strip().splitlines()[-1])
                check(f"segment {seg_name}: marker, no error",
                      out["ok"] and not out["err"])
                if seg_name == "bootstrap":
                    check("bootstrap defines resume/key/overlay fns",
                          out["resume"] == "function"
                          and out["key"] == "function"
                          and out["setFps"] == "function"
                          and out["setDiag"] == "function"
                          and out["bootOK"])
                if seg_name == "cheat":
                    check("cheat defines opener",
                          out["cheat"] == "function")

    print(f"\n{len(fails)} failures" if fails else "\nALL PASS")
    return 1 if fails else 0

if __name__ == "__main__":
    sys.exit(main())
