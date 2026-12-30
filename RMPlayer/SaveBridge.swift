import CryptoKit
import Foundation

/// Large-capacity save storage bridging JS localStorage to native
/// files.
///
/// Why: MV/MZ web builds save through localStorage, and WKWebView's
/// localStorage quota is only a few MB. Games with big saves plus a
/// global-save plugin (which also writes localStorage) hit
/// "Save data too big", after which global-save read/write can throw
/// and crash the game (observed on device 2026-12-30 when opening a
/// replay gallery). This bridge keeps the synchronous localStorage
/// API the engine expects, but backs it with per-game files in the
/// app container, so quota is effectively the device's free space.
///
/// Design:
/// - Native side owns one JSON KV file per game identity (hash of
///   picked folder path + game-root relative path).
/// - At document start the KV is preloaded into JS (chunked into
///   ~1.5 MB user scripts; >20 MB total logs a degradation note,
///   >64 MB preloads by priority and logs what was left out).
/// - JS hooks localStorage with a synchronous in-memory shim;
///   writes are merged/debounced and posted to native, large values
///   (>1 MB) are chunked. Native writes are debounced + atomic.
/// - First run for a game migrates existing real localStorage
///   entries into native storage (native wins on conflict), guarded
///   by a marker key so cleared saves never resurrect.
final class SaveStore {
    static let migratedMarkerKey = "__rm_migrated_v1"
    static let largePreloadThreshold = 20 * 1024 * 1024
    static let maxPreloadBytes = 64 * 1024 * 1024
    private static let chunkScriptBytes = 1_500_000

    let identity: String
    let identitySeed: String
    /// Set when an empty store recovered saves from another
    /// directory (legacy absolute-path identity): source dir hash
    /// prefix + recovered key count, surfaced in the diag log.
    private(set) var recoveredFrom: String?
    private(set) var recoveredKeys = 0
    /// Load diagnostics for the 0-keys mystery (device v1.15:
    /// ready with 0 keys, migrated=yes): distinguishes missing
    /// file / corrupt JSON / marker-only store (cleared) so the
    /// diag log says why instead of just "0 keys".
    private(set) var loadNote = "not-loaded"
    private let directory: URL
    private var values: [String: String] = [:]
    private var chunkBuffers: [String: [Int: String]] = [:]
    private let queue = DispatchQueue(label: "rmplayer.savestore")
    private var pendingWrite: DispatchWorkItem?

    init(identitySeed: String) {
        self.identitySeed = identitySeed
        let digest = SHA256.hash(data: Data(identitySeed.utf8))
        identity = digest.map { String(format: "%02x", $0) }.joined()
            .prefix(32).description
        directory = Self.baseDirectory()
            .appendingPathComponent(identity, isDirectory: true)
        load()
        recoverOrphanedSavesIfEmpty()
        writeIdentityMeta()
    }

    private var realKeyCount: Int {
        values.keys.filter { $0 != Self.migratedMarkerKey }.count
    }

    /// If this identity's store is empty but another save directory
    /// holds data, adopt the richest one. This rescues saves made
    /// under the old absolute-path identity after the seed changed
    /// to folder-name based (or after re-picking moved the path):
    /// the game must never silently start from an empty store
    /// while its saves sit in a sibling directory.
    /// Guard against stealing another game's saves: directories
    /// with an identity meta naming a different folder are skipped;
    /// only legacy directories (no meta, pre-v1.9) or same-folder
    /// ones are candidates. The source directory is left untouched
    /// (copy, not move), so nothing can be lost by recovering.
    private func recoverOrphanedSavesIfEmpty() {
        guard realKeyCount == 0 else { return }
        let fm = FileManager.default
        let base = Self.baseDirectory()
        guard let dirs = try? fm.contentsOfDirectory(
            at: base, includingPropertiesForKeys: [.isDirectoryKey])
        else { return }
        let myFolder = identitySeed.split(separator: "|").first
            .map(String.init) ?? identitySeed
        var best: (dir: URL, values: [String: String], keys: Int)?
        for dir in dirs where dir.lastPathComponent != identity {
            let metaFile = dir.appendingPathComponent("identity.json")
            if let data = try? Data(contentsOf: metaFile),
               let meta = try? JSONSerialization.jsonObject(with: data)
                   as? [String: String],
               let folder = meta["folder"], folder != myFolder {
                continue // another game's store: never adopt
            }
            let file = dir.appendingPathComponent("store.json")
            guard let data = try? Data(contentsOf: file),
                  let dict = try? JSONSerialization.jsonObject(with: data)
                      as? [String: String] else { continue }
            let keys = dict.keys
                .filter { $0 != Self.migratedMarkerKey }.count
            if keys > 0 && keys > (best?.keys ?? 0) {
                best = (dir, dict, keys)
            }
        }
        guard let found = best else { return }
        for (key, value) in found.values where values[key] == nil {
            values[key] = value
        }
        recoveredFrom = String(found.dir.lastPathComponent.prefix(8))
        recoveredKeys = found.keys
        writeNow()
        NSLog("RMPlayer: save store recovered \(found.keys) keys " +
              "from orphaned directory \(recoveredFrom ?? "?")")
    }

    /// Records which folder this store belongs to, so future
    /// recovery can tell same-game orphans from other games.
    private func writeIdentityMeta() {
        let folder = identitySeed.split(separator: "|").first
            .map(String.init) ?? identitySeed
        let meta: [String: String] = [
            "folder": folder, "seed": identitySeed,
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: meta) else { return }
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        try? data.write(
            to: directory.appendingPathComponent("identity.json"),
            options: [.atomic])
    }

    private static func baseDirectory() -> URL {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first!
        return support.appendingPathComponent("RMPlayerSaves", isDirectory: true)
    }

    private var storeFile: URL {
        directory.appendingPathComponent("store.json")
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: storeFile.path)
        else { loadNote = "store.json missing (fresh or cleared)"; return }
        do {
            let data = try Data(contentsOf: storeFile)
            let object = try JSONSerialization.jsonObject(with: data)
            guard let dict = object as? [String: String] else {
                loadNote = "store.json not a string dict (\(data.count)B)"
                return
            }
            values = dict
            loadNote = "store.json \(data.count)B, " +
                "\(dict.count) raw keys" +
                (realKeyCount == 0 && migrated
                    ? " (marker only: saves were cleared or never written)"
                    : "")
        } catch {
            loadNote = "store.json load FAIL: \(error)"
        }
    }

    var totalBytes: Int {
        values.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
    }

    var migrated: Bool { values[Self.migratedMarkerKey] != nil }

    /// User scripts that preload the KV into JS, in order. The shim
    /// script itself is appended by the caller after these.
    func preloadScripts() -> [String] {
        // Priority: global/config first, then save slots, then rest,
        // so a truncated preload still carries the important keys.
        func rank(_ key: String) -> Int {
            let k = key.lowercased()
            if k.contains("global") || k.contains("config") { return 0 }
            if k.contains("file") { return 1 }
            return 2
        }
        let sorted = values
            .filter { $0.key != Self.migratedMarkerKey }
            .sorted { (rank($0.key), $0.key) < (rank($1.key), $1.key) }
        var scripts: [String] = []
        var chunk: [String: String] = [:]
        var chunkBytes = 0
        var preloadedBytes = 0
        var dropped = 0
        func flushChunk() {
            guard !chunk.isEmpty,
                  let data = try? JSONSerialization.data(withJSONObject: chunk),
                  var json = String(data: data, encoding: .utf8) else { return }
            // Raw U+2028/U+2029 are valid JSON but break JS literals
            // in older engines; escape them.
            json = json.replacingOccurrences(of: "\u{2028}", with: "\\u2028")
                       .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
            scripts.append(
                "window.__rmSavePreload=Object.assign(" +
                "window.__rmSavePreload||{}," + json + ");")
            chunk = [:]
            chunkBytes = 0
        }
        for (key, value) in sorted {
            let size = key.utf8.count + value.utf8.count
            if preloadedBytes + size > Self.maxPreloadBytes {
                dropped += 1
                continue
            }
            if chunkBytes + size > Self.chunkScriptBytes && !chunk.isEmpty {
                flushChunk()
            }
            chunk[key] = value
            chunkBytes += size
            preloadedBytes += size
        }
        flushChunk()
        let meta: [String: Any] = [
            "migrated": migrated,
            "dir": String(identity.prefix(8)),
            "recoveredFrom": recoveredFrom ?? "",
            "recoveredKeys": recoveredKeys,
            "keys": sorted.count - dropped,
            "bytes": preloadedBytes,
            "large": totalBytes > Self.largePreloadThreshold,
            "dropped": dropped,
            "loadNote": loadNote,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: meta),
           let json = String(data: data, encoding: .utf8) {
            scripts.insert("window.__rmSaveMeta=" + json + ";", at: 0)
        }
        return scripts
    }

    // MARK: - Writes from JS

    func handle(message body: Any) {
        guard let dict = body as? [String: Any],
              let op = dict["op"] as? String else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            switch op {
            case "batch":
                guard let entries = dict["entries"] as? [String: Any]
                else { return }
                for (key, value) in entries {
                    if let string = value as? String {
                        self.values[key] = string
                    } else if value is NSNull {
                        self.values.removeValue(forKey: key)
                    }
                }
                self.scheduleWrite()
            case "chunk":
                guard let key = dict["key"] as? String,
                      let id = dict["id"] as? String,
                      let index = dict["index"] as? Int,
                      let total = dict["total"] as? Int,
                      let data = dict["data"] as? String else { return }
                var parts = self.chunkBuffers[id] ?? [:]
                parts[index] = data
                if parts.count >= total {
                    self.chunkBuffers.removeValue(forKey: id)
                    let joined = (0..<total).map { parts[$0] ?? "" }.joined()
                    self.values[key] = joined
                    self.scheduleWrite()
                } else {
                    self.chunkBuffers[id] = parts
                }
            case "clear":
                let marker = self.values[Self.migratedMarkerKey]
                self.values = [:]
                if let marker = marker {
                    self.values[Self.migratedMarkerKey] = marker
                }
                self.scheduleWrite()
            case "flush":
                self.writeNow()
            default:
                break
            }
        }
    }

    private func scheduleWrite() {
        pendingWrite?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.writeNow() }
        pendingWrite = work
        queue.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func writeNow() {
        pendingWrite?.cancel()
        pendingWrite = nil
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: values)
            try data.write(to: storeFile, options: [.atomic])
        } catch {
            NSLog("RMPlayer: save store write failed: \(error)")
        }
    }

    /// Synchronous flush for app-background / clear flows.
    func flush() {
        queue.sync { writeNow() }
    }

    func clearAll() {
        queue.sync {
            values = [:]
            chunkBuffers = [:]
            pendingWrite?.cancel()
            pendingWrite = nil
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Deletes every game's native save store (menu "clear saves").
    static func clearAllStores() {
        try? FileManager.default.removeItem(at: baseDirectory())
    }
}

/// The JS localStorage shim, injected at document start after the
/// preload scripts. Synchronous reads/writes against an in-memory
/// map; persistence is posted to native (merged + debounced, large
/// values chunked). Migration from real localStorage happens here
/// on first run (native wins, marker prevents resurrection).
enum SaveBridgeJS {
    static let script = #"""
(function() {
  var meta = window.__rmSaveMeta || {};
  var data = window.__rmSavePreload || {};
  window.__rmSavePreload = null;
  var real = null;
  try { real = window.localStorage; } catch (e) {}
  function diag(msg, level) {
    if (window.__rmDiag) window.__rmDiag(msg, level);
  }
  var pending = {};       // key -> string value, or null = delete
  var timer = null;
  var chunkSeq = 0;
  function post(msg) {
    try {
      window.webkit.messageHandlers.rmSave.postMessage(msg);
    } catch (e) { diag('save bridge post failed: ' + e, 'error'); }
  }
  function flush() {
    if (timer) { clearTimeout(timer); timer = null; }
    var keys = Object.keys(pending);
    if (!keys.length) return;
    var batch = {};
    keys.forEach(function(k) {
      var v = pending[k];
      if (v !== null && v.length > 1048576) {
        // Large value: chunk it so no single bridge message is huge.
        var id = 'c' + (++chunkSeq) + '-' + Date.now();
        var total = Math.ceil(v.length / 524288);
        for (var i = 0; i < total; i++) {
          post({ op: 'chunk', key: k, id: id, index: i, total: total,
                 data: v.slice(i * 524288, (i + 1) * 524288) });
        }
      } else {
        batch[k] = v;
      }
    });
    pending = {};
    if (Object.keys(batch).length) post({ op: 'batch', entries: batch });
  }
  window.__rmSaveFlush = flush;
  function queueWrite(k, v) {
    pending[k] = v;  // latest wins: rapid rewrites merge into one
    if (!timer) timer = setTimeout(flush, 300);
  }
  // First-run migration: import existing real localStorage entries
  // that native does not have yet (native wins on conflict). The
  // marker is written through the same bridge, so later launches
  // skip migration and cleared saves stay cleared.
  if (!meta.migrated && real) {
    var migratedKeys = 0, migratedBytes = 0;
    try {
      for (var i = 0; i < real.length; i++) {
        var k = real.key(i);
        if (k === null || Object.prototype.hasOwnProperty.call(data, k)) {
          continue;
        }
        var v = real.getItem(k);
        if (v === null) continue;
        data[k] = v;
        queueWrite(k, v);
        migratedKeys++;
        migratedBytes += k.length + v.length;
      }
    } catch (e) { diag('save migration read failed: ' + e, 'warn'); }
    queueWrite('__rm_migrated_v1', '1');
    flush();
    if (migratedKeys) {
      diag('save bridge: migrated ' + migratedKeys + ' localStorage ' +
           'keys (' + migratedBytes + ' chars) to native storage');
    }
  }
  if (meta.large) {
    diag('save bridge: preload ' + meta.bytes + ' bytes in chunks ' +
         '(>20MB degradation path)', 'warn');
  }
  if (meta.dropped) {
    diag('save bridge: ' + meta.dropped + ' keys exceeded preload ' +
         'cap and were not preloaded', 'error');
  }
  diag('save bridge ready: ' + Object.keys(data).length + ' keys, ' +
       (meta.bytes || 0) + ' bytes preloaded, dir=' +
       (meta.dir || '?') + ', migrated=' + (meta.migrated ? 'yes' : 'no') +
       (meta.recoveredKeys
         ? ', recovered ' + meta.recoveredKeys + ' keys from dir ' +
           meta.recoveredFrom
         : '') +
       (Object.keys(data).length === 0
         ? ' [0 keys: ' + (meta.loadNote || 'no native note') +
           '; real localStorage keys=' +
           (real ? real.length : 'unavailable') + ']'
         : ''));

  var shim = {
    getItem: function(k) {
      k = String(k);
      return Object.prototype.hasOwnProperty.call(data, k) ? data[k] : null;
    },
    setItem: function(k, v) {
      k = String(k); v = String(v);
      data[k] = v;
      queueWrite(k, v);
      // Best-effort mirror of small values into real localStorage as
      // a downgrade backup; quota errors are expected and ignored.
      if (real && v.length < 1048576) {
        try { real.setItem(k, v); } catch (e) {}
      }
    },
    removeItem: function(k) {
      k = String(k);
      delete data[k];
      queueWrite(k, null);
      if (real) { try { real.removeItem(k); } catch (e) {} }
    },
    clear: function() {
      data = {};
      pending = {};
      post({ op: 'clear' });
      if (real) { try { real.clear(); } catch (e) {} }
    },
    key: function(i) {
      var keys = Object.keys(data);
      return i >= 0 && i < keys.length ? keys[i] : null;
    }
  };
  Object.defineProperty(shim, 'length', {
    get: function() { return Object.keys(data).length; }
  });
  // Proxy so direct property access (localStorage.foo / =) also
  // routes through the shim, like real Storage named properties.
  var exposed = shim;
  try {
    exposed = new Proxy(shim, {
      get: function(target, prop) {
        if (prop in target) return target[prop];
        if (typeof prop === 'string' &&
            Object.prototype.hasOwnProperty.call(data, prop)) {
          return data[prop];
        }
        return undefined;
      },
      set: function(target, prop, value) {
        if (typeof prop === 'string') { shim.setItem(prop, value); return true; }
        return false;
      },
      deleteProperty: function(target, prop) {
        if (typeof prop === 'string') shim.removeItem(prop);
        return true;
      },
      has: function(target, prop) {
        return prop in target ||
          Object.prototype.hasOwnProperty.call(data, prop);
      },
      ownKeys: function() { return Object.keys(data); },
      getOwnPropertyDescriptor: function(target, prop) {
        if (Object.prototype.hasOwnProperty.call(data, prop)) {
          return { enumerable: true, configurable: true, value: data[prop] };
        }
        return Object.getOwnPropertyDescriptor(target, prop);
      }
    });
  } catch (e) {}
  try {
    Object.defineProperty(window, 'localStorage', {
      get: function() { return exposed; }, configurable: true
    });
  } catch (e) {
    diag('save bridge: localStorage hook failed: ' + e, 'error');
  }
  window.addEventListener('pagehide', flush);
  window.addEventListener('beforeunload', flush);
  document.addEventListener('visibilitychange', function() {
    if (document.visibilityState === 'hidden') flush();
  });
})();
"""#
}
