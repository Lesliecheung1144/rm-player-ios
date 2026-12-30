import Foundation
import WebKit

/// Serves game files from the user-picked folder over rmgame:// so that
/// XHR/fetch of data/*.json, wasm loading and media Range requests all
/// behave like a real web origin (file:// would block XHR).
final class GameSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "rmgame"
    static let startURL = URL(string: "rmgame://game/index.html")!

    /// Current game root; set before loading, may change when the user
    /// picks a different game.
    var rootURL: URL?

    /// When on (default), porter-added cheat-menu scripts are
    /// stripped from index.html and cheat/zzz_ file requests get an
    /// empty JS/JSON body instead of the real file or a 404. The
    /// game files on disk are never modified; toggling takes effect
    /// on reload. See RangeAndMime.isCheatMenuFileName.
    var disableCheatMenu = true

    private let ioQueue = DispatchQueue(label: "rmplayer.scheme.io",
                                        qos: .userInitiated,
                                        attributes: .concurrent)
    private var cancelled = Set<ObjectIdentifier>()
    private let lock = NSLock()

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              let root = rootURL else {
            fail(urlSchemeTask, code: 404)
            return
        }
        let rangeHeader = urlSchemeTask.request.value(forHTTPHeaderField: "Range")
        ioQueue.async { [weak self] in
            self?.serve(task: urlSchemeTask, url: url, root: root, rangeHeader: rangeHeader)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        lock.lock()
        cancelled.insert(ObjectIdentifier(urlSchemeTask as AnyObject))
        lock.unlock()
    }

    private func isCancelled(_ task: WKURLSchemeTask) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled.contains(ObjectIdentifier(task as AnyObject))
    }

    private func finish(_ task: WKURLSchemeTask) {
        lock.lock()
        cancelled.remove(ObjectIdentifier(task as AnyObject))
        lock.unlock()
    }

    // MARK: - Serving

    private func serve(task: WKURLSchemeTask, url: URL, root: URL, rangeHeader: String?) {
        // url.path is percent-decoded by Foundation.
        guard let components = RangeAndMime.safeComponents(fromURLPath: url.path) else {
            fail(task, code: 403)
            return
        }
        var parts = components.isEmpty ? ["index.html"] : components
        // Disabled cheat menu: answer cheat/zzz_ requests with an
        // empty body (not 404) so PluginManager / config loaders
        // that still ask for them do not error out.
        if disableCheatMenu, let last = parts.last,
           RangeAndMime.isCheatMenuFileName(last) {
            let ext = (last as NSString).pathExtension.lowercased()
            let body = Data((ext == "json" ? "{}"
                             : "/* rmplayer: cheat menu disabled */").utf8)
            respond(task: task, url: url, status: 200,
                    headers: ["Content-Type": RangeAndMime.mimeType(
                                forPathExtension: ext),
                              "Content-Length": "\(body.count)",
                              "Cache-Control": "no-store"],
                    body: body)
            return
        }
        // Empty-name audio (audio/me/.ogg and friends): the game
        // asked to play a track with no name set. Answer 200 with
        // generated silence so the engine load succeeds and moves
        // on, instead of a 404 that blocks on its Retry dialog
        // every frame. Second layer behind the JS AudioManager
        // empty-name guard, for direct createBuffer/fetch callers.
        // Normal missing files still fall through to the 404 below.
        if let last = parts.last,
           RangeAndMime.isEmptyNameAudioFile(last) {
            let body = RangeAndMime.silentWAVData()
            respond(task: task, url: url, status: 200,
                    headers: ["Content-Type": "audio/wav",
                              "Content-Length": "\(body.count)",
                              "Cache-Control": "no-store"],
                    body: body)
            return
        }
        guard var fileURL = resolve(parts: parts, under: root)
                ?? resolveAudioFallback(parts: parts, under: root) else {
            fail(task, code: 404)
            return
        }
        if GameStore.shared.isDirectory(fileURL) {
            parts.append("index.html")
            guard let indexURL = resolve(parts: parts, under: root) else {
                fail(task, code: 404)
                return
            }
            fileURL = indexURL
        }
        // Final traversal guard on the standardized path.
        let rootPath = root.standardizedFileURL.path
        let filePath = fileURL.standardizedFileURL.path
        guard RangeAndMime.isPath(filePath, insideRoot: rootPath) else {
            fail(task, code: 403)
            return
        }

        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: filePath),
              let size = (attrs[.size] as? NSNumber)?.int64Value else {
            fail(task, code: 404)
            return
        }

        // Disabled cheat menu: strip cheat <script> tags from the
        // entry page. Only index.html is rewritten (small, text);
        // everything else streams untouched. The stripped names are
        // logged into the diagnostics log via an inline script
        // (document-start diagnostics are already installed).
        if disableCheatMenu,
           fileURL.lastPathComponent.lowercased() == "index.html",
           size < 2_000_000,
           let data = try? Data(contentsOf: fileURL),
           let html = String(data: data, encoding: .utf8) {
            let (rewritten, stripped) =
                RangeAndMime.stripCheatScripts(fromHTML: html)
            if !stripped.isEmpty {
                let names = stripped.joined(separator: ", ")
                    .replacingOccurrences(of: "'", with: "")
                let logScript = "<script>window.__rmDiag&&window.__rmDiag(" +
                    "'cheat-menu disabled: stripped \(names)');</script>"
                var out = rewritten
                if let range = out.range(of: "</body>",
                                         options: [.caseInsensitive]) {
                    out.replaceSubrange(range, with: logScript + "</body>")
                } else {
                    out += logScript
                }
                let body = Data(out.utf8)
                respond(task: task, url: url, status: 200,
                        headers: ["Content-Type":
                                    "text/html; charset=utf-8",
                                  "Content-Length": "\(body.count)",
                                  "Cache-Control": "no-store"],
                        body: body)
                return
            }
        }

        let mime = RangeAndMime.mimeType(forPathExtension: fileURL.pathExtension)
        var status = 200
        var headers: [String: String] = [
            "Content-Type": mime,
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-store"
        ]
        var offset: Int64 = 0
        var length: Int64 = size

        switch RangeAndMime.parseRange(header: rangeHeader, fileSize: size) {
        case .full:
            headers["Content-Length"] = "\(size)"
        case .partial(let range):
            status = 206
            offset = range.start
            length = range.length
            headers["Content-Length"] = "\(range.length)"
            headers["Content-Range"] = "bytes \(range.start)-\(range.end)/\(size)"
        case .unsatisfiable:
            headers["Content-Range"] = "bytes */\(size)"
            headers["Content-Length"] = "0"
            respond(task: task, url: url, status: 416, headers: headers, body: nil)
            return
        }

        guard let response = HTTPURLResponse(url: url,
                                             statusCode: status,
                                             httpVersion: "HTTP/1.1",
                                             headerFields: headers) else {
            fail(task, code: 500)
            return
        }
        DispatchQueue.main.async {
            if !self.isCancelled(task) { task.didReceive(response) }
        }

        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            fail(task, code: 404)
            return
        }
        defer { try? handle.close() }
        if offset > 0 { try? handle.seek(toOffset: UInt64(offset)) }

        var remaining = length
        let chunkSize = 256 * 1024
        while remaining > 0 {
            if isCancelled(task) { finish(task); return }
            let toRead = Int(min(Int64(chunkSize), remaining))
            let data = handle.readData(ofLength: toRead)
            if data.isEmpty { break }
            remaining -= Int64(data.count)
            DispatchQueue.main.sync {
                if !self.isCancelled(task) { task.didReceive(data) }
            }
        }
        DispatchQueue.main.async {
            if !self.isCancelled(task) { task.didFinish() }
            self.finish(task)
        }
    }

    /// Resolves path components under root, falling back to a
    /// case-insensitive match per component (games authored on Windows
    /// often reference Img/ while the folder is img/, etc.).
    private func resolve(parts: [String], under root: URL) -> URL? {
        let fm = FileManager.default
        var current = root
        for part in parts {
            let exact = current.appendingPathComponent(part)
            if fm.fileExists(atPath: exact.path) {
                current = exact
                continue
            }
            guard let children = try? fm.contentsOfDirectory(atPath: current.path)
            else { return nil }
            let matches = children.filter {
                $0.lowercased() == part.lowercased()
            }
            // Exact match was handled above. If several entries differ
            // only by case, guessing could serve the wrong file
            // (wrong voice/image), so refuse instead of picking one.
            guard matches.count == 1, let match = matches.first else {
                return nil
            }
            current = current.appendingPathComponent(match)
        }
        return current
    }

    /// When the exact audio file is missing, try the same basename
    /// with alternate audio extensions (MV/MZ ask for .m4a on mobile
    /// even when only .ogg ships). MIME is derived from the actual
    /// file served, so the page sees the real format.
    private func resolveAudioFallback(parts: [String], under root: URL) -> URL? {
        guard let last = parts.last else { return nil }
        let ext = (last as NSString).pathExtension
        let fallbacks = RangeAndMime.audioFallbackExtensions(forExtension: ext)
        guard !fallbacks.isEmpty else { return nil }
        let base = (last as NSString).deletingPathExtension
        for alt in fallbacks {
            var altParts = parts
            altParts[altParts.count - 1] = base + "." + alt
            if let url = resolve(parts: altParts, under: root),
               !GameStore.shared.isDirectory(url) {
                return url
            }
        }
        return nil
    }

    private func respond(task: WKURLSchemeTask, url: URL, status: Int,
                         headers: [String: String], body: Data?) {
        guard let response = HTTPURLResponse(url: url,
                                             statusCode: status,
                                             httpVersion: "HTTP/1.1",
                                             headerFields: headers) else {
            fail(task, code: 500)
            return
        }
        DispatchQueue.main.async {
            if !self.isCancelled(task) {
                task.didReceive(response)
                if let body = body { task.didReceive(body) }
                task.didFinish()
            }
            self.finish(task)
        }
    }

    private func fail(_ task: WKURLSchemeTask, code: Int) {
        guard let url = task.request.url else { return }
        let body = Data("RMPlayer: \(code)".utf8)
        // no-store even on errors: a cached 404 (or a cached file from
        // a previously picked game at the same rmgame:// path) must
        // never shadow the current folder's files.
        respond(task: task, url: url, status: code,
                headers: ["Content-Type": "text/plain; charset=utf-8",
                          "Content-Length": "\(body.count)",
                          "Cache-Control": "no-store"],
                body: body)
    }
}
