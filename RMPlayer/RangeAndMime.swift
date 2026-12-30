import Foundation

/// Pure, dependency-free helpers for the custom URL scheme handler.
/// Kept free of UIKit/WebKit so the logic can be unit-tested anywhere.
enum RangeAndMime {

    // MARK: - MIME

    static func mimeType(forPathExtension ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "txt", "md": return "text/plain; charset=utf-8"
        case "xml": return "application/xml; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "bmp": return "image/bmp"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "ogg": return "audio/ogg"
        case "oga": return "audio/ogg"
        case "m4a": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "aac": return "audio/aac"
        case "flac": return "audio/flac"
        case "opus": return "audio/opus"
        case "webm": return "video/webm"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "wasm": return "application/wasm"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        // RPG Maker encrypted assets and other binary payloads.
        case "rpgmvp", "rpgmvo", "rpgmvm",
             "png_", "ogg_", "m4a_", "mp3_", "wav_", "jpg_", "jpeg_", "webp_":
            return "application/octet-stream"
        default:
            return "application/octet-stream"
        }
    }

    // MARK: - Audio extension fallback

    /// Alternate audio extensions to try when the requested file does
    /// not exist. MV/MZ request .m4a on mobile user agents even when
    /// the game only ships .ogg (and vice versa on desktop-authored
    /// packs), so serve the same-named file in another format; the
    /// injected Vorbis decoder handles .ogg content either way.
    /// Returns [] for non-audio extensions.
    static func audioFallbackExtensions(forExtension ext: String) -> [String] {
        switch ext.lowercased() {
        case "m4a": return ["ogg", "oga", "mp3", "wav"]
        case "ogg": return ["m4a", "mp3", "wav"]
        case "oga": return ["ogg", "m4a", "mp3", "wav"]
        case "opus": return ["ogg", "m4a", "mp3"]
        case "mp3": return ["ogg", "m4a", "wav"]
        case "wav": return ["ogg", "m4a", "mp3"]
        case "aac": return ["m4a", "ogg", "mp3"]
        // RPG Maker encrypted audio variants. MV on mobile requests
        // .rpgmvm (encrypted m4a) even when the pack only ships
        // .rpgmvo (encrypted ogg) -- observed in the wild 2026-12-30.
        case "ogg_": return ["m4a_"]
        case "m4a_": return ["ogg_"]
        case "rpgmvo": return ["rpgmvm"]
        case "rpgmvm": return ["rpgmvo"]
        // NOTE: no image fallback. Serving a plain .png for a
        // .rpgmvp request makes decryption plugins throw
        // "Header is wrong" and breaks startup (observed 2026-12-30);
        // a clean 404 lets the engine/plugin use its own fallback.
        default: return []
        }
    }

    // MARK: - Path safety

    /// Splits a URL path into safe relative components.
    /// Returns nil if the path tries to escape the game root (".." etc.).
    /// An empty result means "the root itself" (caller serves index.html).
    static func safeComponents(fromURLPath path: String) -> [String]? {
        var result: [String] = []
        for raw in path.split(separator: "/", omittingEmptySubsequences: true) {
            let part = String(raw)
            if part == "." { continue }
            if part == ".." { return nil }
            if part.contains("\0") { return nil }
            result.append(part)
        }
        return result
    }

    /// True when `candidate` (already standardized) is `root` or inside it.
    static func isPath(_ candidate: String, insideRoot root: String) -> Bool {
        let r = root.hasSuffix("/") ? String(root.dropLast()) : root
        return candidate == r || candidate.hasPrefix(r + "/")
    }

    // MARK: - Porter cheat-menu disabling

    /// True for file names that look like a porter-added cheat menu
    /// rather than part of the original game: the basename contains
    /// "cheat" or starts with "zzz_" (case-insensitive). Deliberately
    /// narrow so normal plugins (YEP_/Drill_/etc.) never match.
    /// Observed in the wild 2026-12-30: index.html directly loading
    /// js/plugins/ZZZ_CheatMenu.js plus a plugins/zzz_config.json
    /// request and MZ-style save probing from an MV game; the
    /// recollection feature it added crashed on global-save access.
    static func isCheatMenuFileName(_ name: String) -> Bool {
        let base = (name as NSString).lastPathComponent.lowercased()
        return base.contains("cheat") || base.hasPrefix("zzz_")
    }

    /// Removes <script src="..."> tags whose src basename matches
    /// isCheatMenuFileName. Returns the rewritten HTML and the list
    /// of stripped src values (for the diagnostics log). All other
    /// markup is returned byte-identical.
    static func stripCheatScripts(fromHTML html: String)
        -> (html: String, stripped: [String]) {
        let pattern = "<script\\b[^>]*\\bsrc\\s*=\\s*[\"']([^\"']+)[\"'][^>]*>" +
                      "(?:\\s*</script\\s*>)?"
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive]) else {
            return (html, [])
        }
        let ns = html as NSString
        let matches = regex.matches(
            in: html, range: NSRange(location: 0, length: ns.length))
        var stripped: [String] = []
        var result = html
        // Replace back-to-front so earlier ranges stay valid.
        for match in matches.reversed() {
            let src = ns.substring(with: match.range(at: 1))
            guard isCheatMenuFileName(src) else { continue }
            stripped.insert(src, at: 0)
            result = (result as NSString).replacingCharacters(
                in: match.range, with: "<!-- rmplayer: cheat script disabled -->")
        }
        return (result, stripped)
    }

    // MARK: - HTTP Range

    struct ByteRange: Equatable {
        var start: Int64
        var end: Int64 // inclusive
        var length: Int64 { end - start + 1 }
    }

    enum RangeResult: Equatable {
        case full              // no / ignorable Range header
        case partial(ByteRange)
        case unsatisfiable     // -> 416
    }

    /// Parses a single-range `Range: bytes=...` header against a file size.
    /// Multi-range requests fall back to the first range (WebKit does not
    /// send multi-range for media playback).
    static func parseRange(header: String?, fileSize: Int64) -> RangeResult {
        guard let header = header, !header.isEmpty else { return .full }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return .full }
        let spec = String(trimmed.dropFirst("bytes=".count))
        let first = spec.split(separator: ",", omittingEmptySubsequences: true).first.map(String.init) ?? ""
        let parts = first.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .full }
        let startText = parts[0].trimmingCharacters(in: .whitespaces)
        let endText = parts[1].trimmingCharacters(in: .whitespaces)
        if fileSize <= 0 { return .unsatisfiable }

        if startText.isEmpty {
            // Suffix range: last N bytes.
            guard let suffix = Int64(endText), suffix > 0 else { return .unsatisfiable }
            let start = max(0, fileSize - suffix)
            return .partial(ByteRange(start: start, end: fileSize - 1))
        }
        guard let start = Int64(startText), start >= 0 else { return .full }
        if start >= fileSize { return .unsatisfiable }
        var end = fileSize - 1
        if !endText.isEmpty {
            guard let parsedEnd = Int64(endText), parsedEnd >= start else {
                return .unsatisfiable
            }
            end = min(parsedEnd, fileSize - 1)
        }
        return .partial(ByteRange(start: start, end: end))
    }
}
