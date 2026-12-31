import Foundation

/// One possible game root found under the folder the user picked.
struct GameCandidate {
    var rootURL: URL          // directory that contains index.html
    var relativePath: String  // relative to the picked folder ("" = itself)
    var engine: String        // "MZ" / "MV" / "未知"
    var coreScripts: [String] // script file names referenced by index.html
    var subdirCounts: [String: Int] // js/data/img/audio/movies -> file count (-1 = missing)
    var score: Int
}

struct FolderEntryInfo {
    var name: String
    var isDirectory: Bool
    var itemCount: Int   // immediate children for directories, -1 unknown
    var sizeBytes: Int64 // files only; -1 unknown
}

/// Persists the user-picked folder as a security-scoped bookmark so the
/// (possibly multi-GB) game data is read in place, never copied.
final class GameStore {
    static let shared = GameStore()

    private let bookmarkKey = "gameFolderBookmark"
    private let relativeRootKey = "gameRootRelativePath"
    private let displayNameKey = "gameFolderDisplayName"
    private let gameTitleKey = "gameTitleFromSystemJSON"
    private let coverDiagnosticKey = "lastCoverDiagnostic"
    private let recentGamesKey = "recentGamesV1"

    /// The picked folder URL while access is being held.
    private(set) var pickedFolderURL: URL?
    private var isAccessing = false

    var hasSavedGame: Bool {
        UserDefaults.standard.data(forKey: bookmarkKey) != nil
    }

    var savedDisplayName: String? {
        UserDefaults.standard.string(forKey: displayNameKey)
    }

    /// System.json gameTitle of the current game, when read.
    /// The picked folder is often named "1" / "www" / a pack
    /// codename (device screenshot v2.3: hero card showed
    /// just "1"), so the library prefers the real title and
    /// only falls back to the folder name.
    var savedGameTitle: String? {
        let t = UserDefaults.standard.string(
            forKey: gameTitleKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (t?.isEmpty == false) ? t : nil
    }

    var savedDisplayTitle: String? {
        savedGameTitle ?? savedDisplayName
    }

    /// Last cover-load diagnostic line (v2.4): cover failure
    /// used to be silent, leaving only a placeholder icon
    /// with no way to tell why. Surfaced in 诊断信息.
    var lastCoverDiagnostic: String? {
        UserDefaults.standard.string(
            forKey: coverDiagnosticKey)
    }

    /// Stable per-game identity seed for the native save store:
    /// picked folder NAME + game-root relative path. The absolute
    /// path must not be part of it: re-picking the same folder (or
    /// iOS changing the container path) changed the hash and the
    /// game silently got an empty save store (device log
    /// 2026-12-30: 9 keys -> 0 keys). Name+relative path survives
    /// re-picking and moving the folder; different games (different
    /// folder names) stay isolated despite sharing one web origin.
    var identitySeed: String? {
        guard let picked = pickedFolderURL else { return nil }
        let rel = UserDefaults.standard.string(forKey: relativeRootKey) ?? ""
        return picked.lastPathComponent + "|" + rel
    }

    // MARK: - System.json info

    struct SystemInfo {
        var gameTitle: String?
        var title1Name: String?
        var title2Name: String?
        var encryptionKey: String?
    }

    /// Pure parse of data/System.json contents (mirrored in
    /// tests). Empty/whitespace titles count as missing.
    static func parseSystemInfo(_ data: Data) -> SystemInfo {
        var info = SystemInfo()
        guard let obj = try? JSONSerialization.jsonObject(
                with: data) as? [String: Any] else {
            return info
        }
        func clean(_ key: String) -> String? {
            let v = (obj[key] as? String)?
                .trimmingCharacters(
                    in: .whitespacesAndNewlines)
            return (v?.isEmpty == false) ? v : nil
        }
        info.gameTitle = clean("gameTitle")
        info.title1Name = clean("title1Name")
        info.title2Name = clean("title2Name")
        info.encryptionKey = clean("encryptionKey")
        return info
    }

    /// Candidate roots for cover/title lookup: the recorded
    /// root first, then www/WWW sub-roots. Legacy records
    /// (or a re-picked outer folder) can point one level
    /// above the real MV root, where data/System.json does
    /// not exist but www/data/System.json does.
    static func coverRootCandidates(_ root: URL) -> [URL] {
        [root,
         root.appendingPathComponent("www", isDirectory: true),
         root.appendingPathComponent("WWW", isDirectory: true)]
    }

    /// First candidate root that actually has
    /// data/System.json, with its parsed info.
    func systemInfo(nearRoot root: URL)
        -> (root: URL, info: SystemInfo)? {
        for candidate in Self.coverRootCandidates(root) {
            let file = candidate.appendingPathComponent(
                "data/System.json")
            if let data = try? Data(contentsOf: file) {
                return (candidate, Self.parseSystemInfo(data))
            }
        }
        return nil
    }

    // MARK: - Save / restore

    func save(pickedFolder: URL, gameRootRelativePath: String,
              engine: String = "") {
        do {
            let data = try pickedFolder.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil)
            let defaults = UserDefaults.standard
            defaults.set(data, forKey: bookmarkKey)
            defaults.set(gameRootRelativePath, forKey: relativeRootKey)
            defaults.set(pickedFolder.lastPathComponent, forKey: displayNameKey)
            let root = gameRootRelativePath.isEmpty
                ? pickedFolder
                : pickedFolder.appendingPathComponent(
                    gameRootRelativePath, isDirectory: true)
            let title = systemInfo(nearRoot: root)?
                .info.gameTitle ?? ""
            if title.isEmpty {
                defaults.removeObject(forKey: gameTitleKey)
            } else {
                defaults.set(title, forKey: gameTitleKey)
            }
            recordRecent(bookmark: data,
                         displayName: pickedFolder.lastPathComponent,
                         relativePath: gameRootRelativePath,
                         engine: engine, title: title)
        } catch {
            NSLog("RMPlayer: bookmark save failed: \(error)")
        }
    }

    // MARK: - Recent games (v1.26 home "读取" tab)
    //
    // Each entry keeps its own security-scoped bookmark +
    // relative root + display name, so switching games from
    // the home list re-points the "current game" keys (and
    // therefore identitySeed / save store) at that game.
    // Saves stay isolated per game exactly as when the
    // folder was re-picked manually.

    struct RecentGame {
        var displayName: String   // picked folder name
        var title: String = ""    // System.json gameTitle
        var relativePath: String
        var engine: String
        var lastPlayed: Date

        /// What the library shows: real game title first,
        /// folder name only when the title is unknown.
        var displayTitle: String {
            title.isEmpty ? displayName : title
        }
    }

    private func recentEntries() -> [[String: Any]] {
        UserDefaults.standard.array(
            forKey: recentGamesKey) as? [[String: Any]] ?? []
    }

    var recentGames: [RecentGame] {
        recentEntries().map {
            RecentGame(
                displayName: $0["name"] as? String ?? "?",
                title: $0["title"] as? String ?? "",
                relativePath: $0["rel"] as? String ?? "",
                engine: $0["engine"] as? String ?? "",
                lastPlayed: Date(timeIntervalSince1970:
                    $0["played"] as? Double ?? 0))
        }
    }

    private func recordRecent(bookmark: Data, displayName: String,
                              relativePath: String, engine: String,
                              title: String = "") {
        let existing = recentEntries()
        // Keep a previously learned title when this record
        // pass could not read System.json (e.g. iCloud file
        // not downloaded yet) instead of forgetting it.
        let keptTitle = title.isEmpty
            ? (existing.first {
                ($0["name"] as? String) == displayName &&
                ($0["rel"] as? String) == relativePath
              }?["title"] as? String ?? "")
            : title
        var entries = existing.filter {
            !(($0["name"] as? String) == displayName &&
              ($0["rel"] as? String) == relativePath)
        }
        entries.insert([
            "bookmark": bookmark,
            "name": displayName,
            "title": keptTitle,
            "rel": relativePath,
            "engine": engine,
            "played": Date().timeIntervalSince1970,
        ], at: 0)
        if entries.count > 8 {
            entries = Array(entries.prefix(8))
        }
        UserDefaults.standard.set(entries, forKey: recentGamesKey)
    }

    /// Switch the current game to a recent entry. Resolves
    /// its bookmark, starts access, re-points the current
    /// keys, and returns the game root URL (nil if the
    /// folder is gone / bookmark unresolvable).
    func activateRecentGame(at index: Int) -> URL? {
        let entries = recentEntries()
        guard entries.indices.contains(index),
              let data = entries[index]["bookmark"] as? Data
        else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data,
                                 options: [],
                                 relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else {
            return nil
        }
        let rel = entries[index]["rel"] as? String ?? ""
        let name = entries[index]["name"] as? String
            ?? url.lastPathComponent
        let engine = entries[index]["engine"] as? String ?? ""
        var bookmark = data
        if stale, let fresh = try? url.bookmarkData(
            options: [], includingResourceValuesForKeys: nil,
            relativeTo: nil) {
            bookmark = fresh
        }
        beginAccessing(url)
        let root = rel.isEmpty
            ? url
            : url.appendingPathComponent(rel, isDirectory: true)
        var title = entries[index]["title"] as? String ?? ""
        if title.isEmpty {
            title = systemInfo(nearRoot: root)?
                .info.gameTitle ?? ""
        }
        let defaults = UserDefaults.standard
        defaults.set(bookmark, forKey: bookmarkKey)
        defaults.set(rel, forKey: relativeRootKey)
        defaults.set(name, forKey: displayNameKey)
        if title.isEmpty {
            defaults.removeObject(forKey: gameTitleKey)
        } else {
            defaults.set(title, forKey: gameTitleKey)
        }
        recordRecent(bookmark: bookmark, displayName: name,
                     relativePath: rel, engine: engine,
                     title: title)
        return root
    }

    /// Remove one recent entry (record only; game files and
    /// saves are untouched).
    func removeRecentGame(at index: Int) {
        var entries = recentEntries()
        guard entries.indices.contains(index) else { return }
        entries.remove(at: index)
        UserDefaults.standard.set(entries, forKey: recentGamesKey)
    }

    /// Library search/sort assembly (v2.2): returns recent
    /// games paired with their original index so selection
    /// still activates the right bookmark after filtering.
    /// sortMode 0 = last played, 1 = name.
    static func libraryItems(
        _ recents: [RecentGame], query: String,
        sortMode: Int
    ) -> [(index: Int, game: RecentGame)] {
        let q = query.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased()
        var items = recents.enumerated().compactMap {
            (i, g) -> (index: Int, game: RecentGame)? in
            if q.isEmpty
                || g.displayTitle.lowercased().contains(q)
                || g.displayName.lowercased().contains(q)
                || g.engine.lowercased().contains(q) {
                return (i, g)
            }
            return nil
        }
        if sortMode == 1 {
            items.sort {
                $0.game.displayTitle.localizedCompare(
                    $1.game.displayTitle) == .orderedAscending
            }
        } else {
            items.sort {
                $0.game.lastPlayed > $1.game.lastPlayed
            }
        }
        return items
    }

    // MARK: - Cover art (v2.2 library)
    //
    // Title picture candidates in priority order. MV keeps
    // title art in img/titles1 (+titles2 overlay), MZ in
    // img/titles; System.json names the exact files. Pure
    // path assembly so tests can mirror it.

    static func coverCandidatePaths(
        title1: String?, title2: String?,
        titles1Listing: [String], titlesListing: [String]
    ) -> [String] {
        var paths: [String] = []
        func add(_ p: String) {
            if !paths.contains(p) { paths.append(p) }
        }
        // Encrypted MV/MZ title art ships as .rpgmvp (or
        // png_): v2.3 only tried plain extensions, so an
        // encrypted game's cover never loaded and the card
        // kept the placeholder (device screenshot). Plain
        // first (a real png beats a stale encrypted copy),
        // encrypted after; coverResult decrypts those.
        let imageExts = ["png", "jpg", "jpeg", "webp",
                         "rpgmvp", "png_"]
        func named(_ dir: String, _ name: String?) {
            guard let name = name, !name.isEmpty else {
                return
            }
            if name.contains(".") {
                add("\(dir)/\(name)")
            } else {
                for ext in imageExts {
                    add("\(dir)/\(name).\(ext)")
                }
            }
        }
        named("img/titles1", title1)
        named("img/titles", title1)
        named("img/titles1", title2)
        named("img/titles", title2)
        for file in titles1Listing.sorted()
        where imageExts.contains(
            (file as NSString).pathExtension.lowercased()) {
            add("img/titles1/\(file)")
        }
        for file in titlesListing.sorted()
        where imageExts.contains(
            (file as NSString).pathExtension.lowercased()) {
            add("img/titles/\(file)")
        }
        return paths
    }

    /// Resolve a recent entry's root without switching the
    /// current game. Caller must balance access via the
    /// returned flag (only stop if we started it and it is
    /// not the currently-held folder).
    private func recentRoot(at index: Int)
        -> (root: URL, startedAccess: Bool)? {
        let entries = recentEntries()
        guard entries.indices.contains(index),
              let data = entries[index]["bookmark"] as? Data
        else { return nil }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: data, options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &stale) else { return nil }
        var started = false
        if pickedFolderURL != url {
            started = url.startAccessingSecurityScopedResource()
        }
        let rel = entries[index]["rel"] as? String ?? ""
        let root = rel.isEmpty
            ? url
            : url.appendingPathComponent(rel, isDirectory: true)
        return (root, started)
    }

    struct CoverResult {
        var data: Data?
        var title: String?
        var diagnostic: String
    }

    /// Cover image for a recent game + learned gameTitle +
    /// a diagnostic line explaining the outcome. Reads
    /// System.json (small) + title folder listings; tries
    /// the recorded root and www/WWW sub-roots; decrypts
    /// .rpgmvp/png_ title art natively (16-byte header +
    /// XOR key, same as encrypted audio). Call off the
    /// main thread; files can be a few MB.
    func coverResult(forRecentAt index: Int) -> CoverResult {
        let entries = recentEntries()
        let folderName = entries.indices.contains(index)
            ? (entries[index]["name"] as? String ?? "?") : "?"
        let rel = entries.indices.contains(index)
            ? (entries[index]["rel"] as? String ?? "") : ""
        func finish(_ data: Data?, _ title: String?,
                    _ diag: String) -> CoverResult {
            let line = "cover[\(folderName) rel=\(rel.isEmpty ? "(root)" : rel)] \(diag)"
            UserDefaults.standard.set(
                line, forKey: coverDiagnosticKey)
            if let title = title, !title.isEmpty,
               entries.indices.contains(index) {
                persistTitle(title, forRecentAt: index)
            }
            return CoverResult(data: data, title: title,
                               diagnostic: line)
        }
        guard let (root, started) = recentRoot(at: index)
        else {
            return finish(nil, nil,
                "FAIL bookmark unresolvable")
        }
        defer {
            if started {
                var url = root
                if !rel.isEmpty {
                    for _ in rel.split(separator: "/") {
                        url.deleteLastPathComponent()
                    }
                }
                url.stopAccessingSecurityScopedResource()
            }
        }
        guard let (gameRoot, info) = systemInfo(
            nearRoot: root) else {
            return finish(nil, nil,
                "FAIL no data/System.json at root or www/WWW"
                + " sub-root (bookmark access or wrong root?)")
        }
        let viaWww = gameRoot != root
        let fm = FileManager.default
        func listing(_ dir: String) -> [String] {
            (try? fm.contentsOfDirectory(
                atPath: gameRoot.appendingPathComponent(
                    dir).path)) ?? []
        }
        let candidates = Self.coverCandidatePaths(
            title1: info.title1Name, title2: info.title2Name,
            titles1Listing: listing("img/titles1"),
            titlesListing: listing("img/titles"))
        var notes: [String] = []
        for path in candidates {
            let file = gameRoot.appendingPathComponent(path)
            guard let attrs = try? fm.attributesOfItem(
                    atPath: file.path),
                  let size = attrs[.size] as? NSNumber,
                  size.int64Value > 0 else { continue }
            if size.int64Value >= 32 * 1024 * 1024 {
                notes.append("\(path) too large")
                continue
            }
            guard let raw = try? Data(contentsOf: file)
            else {
                notes.append("\(path) unreadable")
                continue
            }
            let ext = (path as NSString).pathExtension
                .lowercased()
            if ext == "rpgmvp" || ext == "png_" {
                guard let key = info.encryptionKey,
                      let plain = NativeAudioFallbackPlayer
                        .decryptMVEncrypted(raw, keyHex: key)
                else {
                    notes.append(
                        "\(path) encrypted but decrypt failed"
                        + " (key \(info.encryptionKey == nil ? "missing" : "bad"))")
                    continue
                }
                return finish(plain, info.gameTitle,
                    "OK \(path) decrypted \(plain.count)B"
                    + (viaWww ? " via www sub-root" : ""))
            }
            return finish(raw, info.gameTitle,
                "OK \(path) \(raw.count)B"
                + (viaWww ? " via www sub-root" : ""))
        }
        return finish(nil, info.gameTitle,
            "FAIL no cover file; title1=\(info.title1Name ?? "nil")"
            + " candidates=\(candidates.count)"
            + (notes.isEmpty ? ""
               : " notes=" + notes.joined(separator: "; ")))
    }

    /// Cover image file data only (legacy wrapper).
    func coverData(forRecentAt index: Int) -> Data? {
        coverResult(forRecentAt: index).data
    }

    /// Store a learned gameTitle on a recent entry (and on
    /// the current-game keys when it is the current game).
    private func persistTitle(_ title: String,
                              forRecentAt index: Int) {
        var entries = recentEntries()
        guard entries.indices.contains(index),
              (entries[index]["title"] as? String) != title
        else { return }
        entries[index]["title"] = title
        UserDefaults.standard.set(
            entries, forKey: recentGamesKey)
        let isCurrent = (entries[index]["name"] as? String)
            == savedDisplayName
            && (entries[index]["rel"] as? String ?? "")
            == (UserDefaults.standard.string(
                forKey: relativeRootKey) ?? "")
        if isCurrent {
            UserDefaults.standard.set(
                title, forKey: gameTitleKey)
        }
    }

    func clearSavedGame() {
        stopAccessing()
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: bookmarkKey)
        defaults.removeObject(forKey: relativeRootKey)
        defaults.removeObject(forKey: displayNameKey)
        defaults.removeObject(forKey: gameTitleKey)
    }

    /// Resolves the bookmark and starts security-scoped access.
    /// Returns the game root URL (picked folder + saved relative path).
    func restoreGameRoot() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data,
                                 options: [],
                                 relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else {
            return nil
        }
        if stale {
            // Refresh the bookmark while we still can.
            if let fresh = try? url.bookmarkData(options: [],
                                                 includingResourceValuesForKeys: nil,
                                                 relativeTo: nil) {
                UserDefaults.standard.set(fresh, forKey: bookmarkKey)
            }
        }
        beginAccessing(url)
        let rel = UserDefaults.standard.string(forKey: relativeRootKey) ?? ""
        if rel.isEmpty { return url }
        return url.appendingPathComponent(rel, isDirectory: true)
    }

    func beginAccessing(_ url: URL) {
        if pickedFolderURL == url && isAccessing { return }
        stopAccessing()
        pickedFolderURL = url
        isAccessing = url.startAccessingSecurityScopedResource()
    }

    func stopAccessing() {
        if let url = pickedFolderURL, isAccessing {
            url.stopAccessingSecurityScopedResource()
        }
        pickedFolderURL = nil
        isAccessing = false
    }

    // MARK: - Discovery

    /// Recursively searches the picked folder for RPG Maker game roots.
    /// The user only picks the outermost folder (e.g. "PC"); we find
    /// www/index.html or any index.html with js/data/img siblings.
    /// Runs synchronously: call from a background queue.
    func discoverCandidates(in picked: URL) -> [GameCandidate] {
        let fm = FileManager.default
        var candidates: [GameCandidate] = []
        var seenRoots = Set<String>()

        func consider(_ dir: URL, relativePath: String) {
            let key = dir.standardizedFileURL.path
            if seenRoots.contains(key) { return }
            let indexURL = dir.appendingPathComponent("index.html")
            guard fm.fileExists(atPath: indexURL.path) else { return }
            seenRoots.insert(key)
            if let candidate = makeCandidate(root: dir, relativePath: relativePath) {
                candidates.append(candidate)
            }
        }

        // Fast paths first: the folder itself and a direct www child.
        consider(picked, relativePath: "")
        let www = picked.appendingPathComponent("www", isDirectory: true)
        if isDirectory(www) { consider(www, relativePath: "www") }
        let wwwUpper = picked.appendingPathComponent("WWW", isDirectory: true)
        if isDirectory(wwwUpper) { consider(wwwUpper, relativePath: "WWW") }
        if candidates.count == 1 && candidates[0].score >= 80 {
            return candidates
        }

        // Breadth-first search, depth-limited and pruned so a multi-GB
        // asset tree does not turn into a full disk walk.
        let pruneNames: Set<String> = [
            "img", "audio", "movies", "data", "js", "css", "fonts",
            "effects", "save", "locales", "swiftshader", "dictionaries",
            "node_modules", ".git", "__macosx"
        ]
        var queue: [(url: URL, rel: String, depth: Int)] = [(picked, "", 0)]
        var visitedDirs = 0
        while !queue.isEmpty && visitedDirs < 3000 {
            let (dir, rel, depth) = queue.removeFirst()
            visitedDirs += 1
            if depth > 0 { consider(dir, relativePath: rel) }
            guard depth < 4 else { continue }
            guard let children = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]) else { continue }
            for child in children {
                guard isDirectory(child) else { continue }
                let name = child.lastPathComponent
                if pruneNames.contains(name.lowercased()) && name.lowercased() != "www" {
                    continue
                }
                let childRel = rel.isEmpty ? name : rel + "/" + name
                queue.append((child, childRel, depth + 1))
            }
        }

        return candidates.sorted { $0.score > $1.score }
    }

    private func makeCandidate(root: URL, relativePath: String) -> GameCandidate? {
        let fm = FileManager.default
        var counts: [String: Int] = [:]
        var present = 0
        for name in ["js", "data", "img", "audio", "movies"] {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            if isDirectory(dir) {
                counts[name] = countFiles(in: dir, cap: 20000)
                if name == "js" || name == "data" || name == "img" { present += 1 }
            } else {
                counts[name] = -1
            }
        }
        // An index.html with none of the RPG Maker sibling folders is
        // almost certainly not a game root (e.g. credits.html folders).
        guard present > 0 else { return nil }

        let scripts = referencedScripts(in: root.appendingPathComponent("index.html"))
        let engine = detectEngine(root: root, scripts: scripts)

        var score = present * 20
        if root.lastPathComponent.lowercased() == "www" { score += 40 }
        if engine != "未知" { score += 20 }
        let depth = relativePath.isEmpty ? 0 : relativePath.split(separator: "/").count
        score -= depth * 5
        _ = fm
        return GameCandidate(rootURL: root,
                             relativePath: relativePath,
                             engine: engine,
                             coreScripts: scripts,
                             subdirCounts: counts,
                             score: score)
    }

    /// Engine judgement for a game root. index.html scripts
    /// first; MZ index.html often references only main.js, so
    /// fall back to the core files present in js/ (case-
    /// insensitive: some packs ship RMMZ_*.js), then sniff
    /// main.js / data/System.json. Also called on relaunch to
    /// refresh the persisted diagnostics header: restoreGameRoot
    /// bypasses discovery, so a header written by an older shell
    /// version (engine unknown) otherwise stuck forever even
    /// after detection improved (device 2026-12-30 v1.20).
    func detectEngine(root: URL, scripts: [String]) -> String {
        let fm = FileManager.default
        let lowered = scripts.map { $0.lowercased() }
        if lowered.contains(where: { $0.contains("rmmz_") }) {
            return "MZ"
        }
        if lowered.contains(where: { $0.contains("rpg_") }) {
            return "MV"
        }
        let jsDir = root.appendingPathComponent("js", isDirectory: true)
        let jsNames = ((try? fm.contentsOfDirectory(
            atPath: jsDir.path)) ?? []).map { $0.lowercased() }
        if jsNames.contains(where: { $0.hasPrefix("rmmz_") }) {
            return "MZ"
        }
        if jsNames.contains(where: { $0.hasPrefix("rpg_") }) {
            return "MV"
        }
        let mainJS = (try? String(
            contentsOf: jsDir.appendingPathComponent("main.js"),
            encoding: .utf8)) ?? ""
        let systemJSON = (try? String(
            contentsOf: root.appendingPathComponent("data/System.json"),
            encoding: .utf8)) ?? ""
        if mainJS.contains("rmmz_") ||
            systemJSON.contains("\"advanced\"") {
            return "MZ"
        }
        if mainJS.contains("rpg_") {
            return "MV"
        }
        return "未知"
    }

    /// Script file names referenced by index.html (src="...js").
    func referencedScripts(in indexURL: URL) -> [String] {
        guard let data = try? Data(contentsOf: indexURL),
              let html = String(data: data, encoding: .utf8) else { return [] }
        var names: [String] = []
        let pattern = "src\\s*=\\s*[\"']([^\"']+\\.js)[\"']"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let range = NSRange(html.startIndex..., in: html)
        for match in regex.matches(in: html, range: range) {
            if let r = Range(match.range(at: 1), in: html) {
                let name = (String(html[r]) as NSString).lastPathComponent
                if !names.contains(name) { names.append(name) }
            }
        }
        return names
    }

    // MARK: - Diagnostics helpers

    /// First-level listing of a folder, for the "not found" diagnostic page.
    func firstLevelListing(of folder: URL) -> [FolderEntryInfo] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: []) else { return [] }
        return children
            .sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
            .map { child in
                if isDirectory(child) {
                    let count = (try? fm.contentsOfDirectory(atPath: child.path).count) ?? -1
                    return FolderEntryInfo(name: child.lastPathComponent,
                                           isDirectory: true,
                                           itemCount: count,
                                           sizeBytes: -1)
                }
                let size = (try? child.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                    .map(Int64.init) ?? -1
                return FolderEntryInfo(name: child.lastPathComponent,
                                       isDirectory: false,
                                       itemCount: -1,
                                       sizeBytes: size)
            }
    }

    func countFiles(in dir: URL, cap: Int) -> Int {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) else { return 0 }
        var count = 0
        for case let url as URL in enumerator {
            if !isDirectory(url) {
                count += 1
                if count >= cap { break }
            }
        }
        return count
    }

    func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            && isDir.boolValue
    }

    static func humanSize(_ bytes: Int64) -> String {
        if bytes < 0 { return "?" }
        let units = ["B", "KB", "MB", "GB"]
        var value = Double(bytes)
        var unit = 0
        while value >= 1024 && unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        return unit == 0 ? "\(bytes) B" : String(format: "%.1f %@", value, units[unit])
    }
}

/// Per-game memory that the WebAudio output route dies on
/// backgrounding and only the native player recovers it
/// (v2.4). Recorded ONLY after the full proof chain
/// (peak=0 -> hard reset -> still peak=0 -> native
/// takeover playing); later foreground returns for that
/// game skip sampling + hard reset and go straight to
/// native (~1s to audible instead of several seconds).
/// Keyed by the same identitySeed as saves (folder name +
/// relative root), so games stay independent. The user
/// can disable the memory or clear it in 设置.
enum NativeAudioMemory {
    static let storeKey = "nativeAudioMemoryV1"
    static let enabledKey = "nativeAudioMemoryEnabled"

    static func isEnabled(
        _ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    static func setEnabled(
        _ on: Bool,
        _ defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: enabledKey)
    }

    private static func store(
        _ defaults: UserDefaults) -> [String: Double] {
        defaults.dictionary(forKey: storeKey)?
            .compactMapValues { ($0 as? NSNumber)?.doubleValue }
            ?? [:]
    }

    static func isRemembered(
        identity: String?,
        _ defaults: UserDefaults = .standard) -> Bool {
        guard let identity = identity, !identity.isEmpty,
              isEnabled(defaults) else { return false }
        return store(defaults)[identity] != nil
    }

    static func record(
        identity: String?,
        _ defaults: UserDefaults = .standard) {
        guard let identity = identity, !identity.isEmpty
        else { return }
        var dict = store(defaults)
        dict[identity] = Date().timeIntervalSince1970
        defaults.set(dict, forKey: storeKey)
    }

    static func count(
        _ defaults: UserDefaults = .standard) -> Int {
        store(defaults).count
    }

    /// Returns how many games were forgotten.
    @discardableResult
    static func clearAll(
        _ defaults: UserDefaults = .standard) -> Int {
        let n = store(defaults).count
        defaults.removeObject(forKey: storeKey)
        return n
    }
}
