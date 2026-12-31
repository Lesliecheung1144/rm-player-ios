import AVFoundation
import Foundation

/// Native audio fallback (v2.3).
///
/// Device evidence through v2.2: after a background return
/// the WebContent process's WebAudio output route can be
/// dead as a whole -- engine context "running", force
/// restart issued, analyser peak=0, AVAudioSession hard
/// reset no help, and even a fresh JS AudioContext playing
/// a correctly decrypted+decoded BGM straight to
/// destination measures peak=0. No JS-side context can
/// make sound then; the only routes left are a page reload
/// (back to title) or playing the audio natively. This
/// player is the native route: BGM/BGS loop tracks plus
/// SE/ME one-shots, decoded natively (stb_vorbis for ogg,
/// AVAudioFile for m4a/mp3/wav, MV/MZ encrypted variants
/// decrypted in-process) and rendered by AVAudioEngine in
/// the shell process, which iOS does not silence.
///
/// Memory: tracks are chunk-scheduled (0.5s buffers, 3 in
/// flight) instead of whole-track PCM buffers -- a 3-minute
/// stereo BGM as Float32 PCM is ~69MB, and the shell
/// footprint was already seen at 303MB. Compressed ogg
/// data held by the decoder is a few MB and is freed on
/// track change/stop. SE buffers are cached with caps and
/// dropped on memory warning.
final class NativeAudioFallbackPlayer {

    /// Diagnostics sink (native diagnostics log). Called on
    /// the player's queue; the owner hops to main.
    var log: ((String) -> Void)?

    /// Game root for resolving audio/<kind>/<name>.<ext>.
    /// Set by the owner before start; security-scoped access
    /// is already held by GameStore for the picked folder.
    var rootURL: URL?

    private(set) var isActive = false
    private(set) var isPausedForBackground = false

    private let queue = DispatchQueue(
        label: "rmplayer.nativeaudio", qos: .userInitiated)
    private let engine = AVAudioEngine()
    private var engineStarted = false

    private final class Track {
        let kind: String
        var name: String
        var ext: String = ""
        var volume: Float = 0.9
        var node = AVAudioPlayerNode()
        var connectedFormat: AVAudioFormat?
        var decoder: OpaquePointer?
        var file: AVAudioFile?
        var tempFileURL: URL?
        var format: AVAudioFormat?
        var loopStart: Int64 = 0
        var loopEnd: Int64 = 0 // 0 = whole track
        var position: Int64 = 0 // next sample to schedule
        var generation = 0
        var inFlight = 0
        var completedFrames: Int64 = 0
        var chunkFrames: AVAudioFrameCount = 24000
        init(kind: String, name: String) {
            self.kind = kind
            self.name = name
        }
    }

    private var tracks: [String: Track] = [:]
    private var seNodes: [AVAudioPlayerNode] = []
    private var seNodeFormats: [AVAudioFormat?] = []
    private var seCache: [String: AVAudioPCMBuffer] = [:]
    private var seCacheFrames: Int64 = 0
    private var seRoundRobin = 0

    static let extensionOrder = ["ogg", "m4a", "mp3", "wav",
                                 "rpgmvo", "rpgmvm", "ogg_", "m4a_"]
    private static let encryptedExts: Set<String> = [
        "rpgmvo", "rpgmvm", "ogg_", "m4a_"]

    // MARK: - Pure helpers (mirrored in Tests/test_logic.py)

    /// MV/MZ encrypted audio: 16-byte fake header, then the
    /// first 16 payload bytes XORed with the 16-byte key
    /// (System.json encryptionKey, 32 hex chars). Mirrors
    /// the engine Decrypter.decryptArrayBuffer.
    static func decryptMVEncrypted(_ data: Data,
                                   keyHex: String) -> Data? {
        guard data.count > 16 else { return nil }
        let hex = Array(keyHex)
        guard hex.count >= 32 else { return nil }
        var key: [UInt8] = []
        key.reserveCapacity(16)
        for i in 0..<16 {
            let pair = String([hex[i * 2], hex[i * 2 + 1]])
            guard let byte = UInt8(pair, radix: 16) else {
                return nil
            }
            key.append(byte)
        }
        var out = Data(data.dropFirst(16))
        let n = min(16, out.count)
        for i in 0..<n {
            out[i] ^= key[i]
        }
        return out
    }

    /// Game volume (track 0-100 x master 0-100) to linear
    /// gain, clamped. JS computes the same value; native
    /// re-clamps so a bad bridge payload cannot blast.
    static func clampedVolume(_ value: Double) -> Float {
        if value.isNaN { return 0 }
        return Float(min(max(value, 0), 1))
    }

    /// LOOPSTART/LOOPLENGTH vorbis comments (samples), as
    /// read by MV/MZ WebAudio for seamless BGM loops.
    /// Scans the head of the (decrypted) ogg data.
    static func loopPoints(inOggData data: Data)
        -> (start: Int64, length: Int64) {
        let head = data.prefix(262144)
        guard let text = String(data: head,
                                encoding: .isoLatin1) else {
            return (0, 0)
        }
        func value(_ key: String) -> Int64 {
            guard let range = text.range(of: key + "=") else {
                return 0
            }
            var digits = ""
            for ch in text[range.upperBound...] {
                if ch.isNumber { digits.append(ch) }
                else { break }
            }
            return Int64(digits) ?? 0
        }
        return (value("LOOPSTART"), value("LOOPLENGTH"))
    }

    // MARK: - Public control (thread-safe, serial queue)

    /// Start native takeover with the given loop tracks.
    /// Completion (on the player queue) reports whether at
    /// least one track is actually playing.
    func start(bgm: [String: Any]?, bgs: [String: Any]?,
               encryptionKey: String?,
               completion: @escaping (Bool, String) -> Void) {
        queue.async { [self] in
            var started: [String] = []
            var failures: [String] = []
            for (kind, payload) in [("bgm", bgm), ("bgs", bgs)] {
                guard let payload = payload,
                      let name = payload["name"] as? String,
                      !name.isEmpty else { continue }
                let volume = Self.clampedVolume(
                    (payload["volume"] as? NSNumber)?.doubleValue
                        ?? 0.9)
                if startTrack(kind: kind, name: name,
                              volume: volume,
                              encryptionKey: encryptionKey) {
                    started.append(kind)
                } else {
                    failures.append(kind)
                }
            }
            isActive = !started.isEmpty
            isPausedForBackground = false
            let detail = "started=\(started.joined(separator: ","))" +
                (failures.isEmpty ? ""
                 : " failed=\(failures.joined(separator: ","))")
            log?("native audio takeover \(detail) " +
                 "engineRunning=\(engine.isRunning)")
            if isActive { schedulePositionEvidence() }
            completion(isActive, detail)
        }
    }

    /// Sync one loop track from an engine playBgm/playBgs.
    func syncTrack(kind: String, name: String, volume: Double,
                   encryptionKey: String?) {
        queue.async { [self] in
            guard isActive else { return }
            if name.isEmpty {
                stopTrack(kind: kind, why: "engine empty name")
                return
            }
            if let track = tracks[kind], track.name == name {
                track.volume = Self.clampedVolume(volume)
                track.node.volume = track.volume
                return
            }
            log?("native audio \(kind) sync track change " +
                 "\(tracks[kind]?.name ?? "-") -> \(name)")
            _ = startTrack(kind: kind, name: name,
                           volume: Self.clampedVolume(volume),
                           encryptionKey: encryptionKey)
        }
    }

    func stopTrackSync(kind: String, why: String) {
        queue.async { [self] in
            guard isActive else { return }
            stopTrack(kind: kind, why: why)
            if tracks.isEmpty {
                isActive = false
                log?("native audio takeover ended " +
                     "(no tracks left, \(why))")
            }
        }
    }

    func setVolume(kind: String, volume: Double) {
        queue.async { [self] in
            guard let track = tracks[kind] else { return }
            track.volume = Self.clampedVolume(volume)
            track.node.volume = track.volume
        }
    }

    /// One-shot SE/ME while native takeover is active.
    func playOneShot(kind: String, name: String,
                     volume: Double, encryptionKey: String?) {
        queue.async { [self] in
            guard isActive, !name.isEmpty else { return }
            playOneShotLocked(kind: kind, name: name,
                              volume: Self.clampedVolume(volume),
                              encryptionKey: encryptionKey)
        }
    }

    func stopAll(why: String) {
        queue.async { [self] in
            for kind in Array(tracks.keys) {
                stopTrack(kind: kind, why: why)
            }
            for node in seNodes { node.stop() }
            if engineStarted {
                engine.pause()
                engineStarted = false
            }
            if isActive {
                log?("native audio takeover stopped (\(why))")
            }
            isActive = false
            isPausedForBackground = false
        }
    }

    /// Background: pause rendering (the game is paused too);
    /// foreground: resume where it left off. Native audio
    /// is not subject to the WebAudio dead-route failure,
    /// so position simply continues.
    func pauseForBackground() {
        queue.async { [self] in
            guard isActive, !isPausedForBackground else { return }
            isPausedForBackground = true
            for track in tracks.values { track.node.pause() }
            log?("native audio paused for background " +
                 positionSummary())
        }
    }

    func resumeForForeground() {
        queue.async { [self] in
            guard isActive else { return }
            _ = AppDelegate.activatePlaybackAudioSession()
            ensureEngineRunning()
            isPausedForBackground = false
            for track in tracks.values { track.node.play() }
            log?("native audio resumed for foreground " +
                 positionSummary() +
                 " engineRunning=\(engine.isRunning)")
            schedulePositionEvidence()
        }
    }

    func handleMemoryWarning() {
        queue.async { [self] in
            let freed = seCache.count
            seCache.removeAll()
            seCacheFrames = 0
            log?("native audio memory warning: dropped " +
                 "\(freed) cached SE buffers")
        }
    }

    var statusSummary: String {
        // Read on the caller's thread for the log header;
        // values are only diagnostic, a stale read is fine.
        if !isActive { return "未接管" }
        let names = tracks.values.map {
            "\($0.kind)=\($0.name).\($0.ext)"
        }.sorted().joined(separator: " ")
        return "接管中 \(names)" +
            (isPausedForBackground ? "（后台暂停）" : "")
    }

    // MARK: - Track lifecycle (player queue only)

    private func ensureEngineRunning() {
        if !engineStarted || !engine.isRunning {
            _ = AppDelegate.activatePlaybackAudioSession()
            do {
                try engine.start()
                engineStarted = true
            } catch {
                log?("native audio engine start FAIL " +
                     error.localizedDescription)
                engineStarted = false
            }
        }
    }

    private func startTrack(kind: String, name: String,
                            volume: Float,
                            encryptionKey: String?) -> Bool {
        stopTrack(kind: kind, why: "restart")
        guard let root = rootURL else {
            log?("native audio \(kind) FAIL no game root")
            return false
        }
        let track = Track(kind: kind, name: name)
        track.volume = volume
        var tried: [String] = []
        for ext in Self.extensionOrder {
            tried.append(ext)
            guard let url = resolveAudioFile(
                root: root, kind: kind, name: name, ext: ext)
            else { continue }
            if openTrack(track, url: url, ext: ext,
                         encryptionKey: encryptionKey) {
                track.ext = ext
                tracks[kind] = track
                ensureEngineRunning()
                track.node.volume = volume
                track.node.play()
                for _ in 0..<3 { scheduleChunk(track) }
                log?("native audio \(kind) playing " +
                     "name=\(name) ext=\(ext) " +
                     "rate=\(Int(track.format?.sampleRate ?? 0)) " +
                     "ch=\(track.format?.channelCount ?? 0) " +
                     "loopStart=\(track.loopStart) " +
                     "loopEnd=\(track.loopEnd) " +
                     "volume=\(String(format: "%.2f", volume)) " +
                     "tried=\(tried.joined(separator: ","))")
                return true
            }
        }
        log?("native audio \(kind) FAIL name=\(name) " +
             "tried=\(tried.joined(separator: ","))")
        return false
    }

    private func openTrack(_ track: Track, url: URL,
                           ext: String,
                           encryptionKey: String?) -> Bool {
        let encrypted = Self.encryptedExts.contains(ext)
        let isOgg = ext == "ogg" || ext == "rpgmvo" ||
            ext == "ogg_"
        if isOgg {
            guard var data = try? Data(contentsOf: url) else {
                return false
            }
            if encrypted {
                guard let key = encryptionKey
                        ?? readEncryptionKey(),
                      let decrypted = Self.decryptMVEncrypted(
                        data, keyHex: key) else {
                    log?("native audio \(track.kind) decrypt " +
                         "FAIL ext=\(ext) (no/invalid key)")
                    return false
                }
                data = decrypted
            }
            let loop = Self.loopPoints(inOggData: data)
            var channels: Int32 = 0
            var sampleRate: Int32 = 0
            var total: UInt32 = 0
            let decoder = data.withUnsafeBytes { raw in
                rm_vorbis_open(
                    raw.baseAddress?.assumingMemoryBound(
                        to: UInt8.self),
                    Int32(data.count), &channels,
                    &sampleRate, &total)
            }
            guard let decoder = decoder, channels > 0,
                  sampleRate > 0 else {
                log?("native audio \(track.kind) vorbis open " +
                     "FAIL ext=\(ext)")
                return false
            }
            track.decoder = decoder
            track.format = AVAudioFormat(
                standardFormatWithSampleRate: Double(sampleRate),
                channels: AVAudioChannelCount(channels))
            track.loopStart = loop.start
            track.loopEnd = loop.length > 0
                ? loop.start + loop.length : 0
            if track.loopEnd > Int64(total), total > 0 {
                track.loopEnd = Int64(total)
            }
        } else {
            var fileURL = url
            if encrypted {
                guard let data = try? Data(contentsOf: url),
                      let key = encryptionKey
                        ?? readEncryptionKey(),
                      let decrypted = Self.decryptMVEncrypted(
                        data, keyHex: key) else {
                    log?("native audio \(track.kind) decrypt " +
                         "FAIL ext=\(ext) (no/invalid key)")
                    return false
                }
                let plainExt = (ext == "rpgmvm" ||
                                ext == "m4a_") ? "m4a" : ext
                let temp = FileManager.default
                    .temporaryDirectory
                    .appendingPathComponent(
                        "rmnative-\(track.kind)-" +
                        "\(UUID().uuidString).\(plainExt)")
                do {
                    try decrypted.write(to: temp)
                } catch {
                    return false
                }
                track.tempFileURL = temp
                fileURL = temp
            }
            guard let file = try? AVAudioFile(
                forReading: fileURL) else {
                log?("native audio \(track.kind) AVAudioFile " +
                     "open FAIL ext=\(ext)")
                if let temp = track.tempFileURL {
                    try? FileManager.default
                        .removeItem(at: temp)
                    track.tempFileURL = nil
                }
                return false
            }
            track.file = file
            track.format = file.processingFormat
        }
        guard let format = track.format else { return false }
        track.chunkFrames = AVAudioFrameCount(
            max(4096, Int(format.sampleRate / 2)))
        connect(track, format: format)
        return true
    }

    private func connect(_ track: Track,
                         format: AVAudioFormat) {
        if track.connectedFormat == nil {
            engine.attach(track.node)
        } else if track.connectedFormat != format {
            engine.disconnectNodeOutput(track.node)
        } else {
            return
        }
        engine.connect(track.node, to: engine.mainMixerNode,
                       format: format)
        track.connectedFormat = format
    }

    private func stopTrack(kind: String, why: String) {
        guard let track = tracks.removeValue(forKey: kind)
        else { return }
        track.generation += 1
        track.node.stop()
        if let decoder = track.decoder {
            rm_vorbis_close(decoder)
            track.decoder = nil
        }
        track.file = nil
        if let temp = track.tempFileURL {
            try? FileManager.default.removeItem(at: temp)
            track.tempFileURL = nil
        }
        if track.connectedFormat != nil {
            engine.disconnectNodeOutput(track.node)
            engine.detach(track.node)
            track.connectedFormat = nil
        }
        log?("native audio \(kind) stopped (\(why)) " +
             "name=\(track.name) playedFrames=" +
             "\(track.completedFrames)")
    }

    // MARK: - Chunk scheduling

    private func scheduleChunk(_ track: Track) {
        guard tracks[track.kind] === track,
              !isPausedForBackground else { return }
        let generation = track.generation
        guard let buffer = readChunk(track) else {
            // EOF handling inside readChunk seeks to the loop
            // point; a nil here means decode is exhausted or
            // broken -- stop scheduling this track.
            return
        }
        track.inFlight += 1
        track.node.scheduleBuffer(
            buffer, completionCallbackType: .dataPlayedBack
        ) { [weak self, weak track] _ in
            guard let self = self, let track = track else {
                return
            }
            self.queue.async {
                track.inFlight -= 1
                track.completedFrames +=
                    Int64(buffer.frameLength)
                guard track.generation == generation,
                      self.tracks[track.kind] === track,
                      !self.isPausedForBackground else {
                    return
                }
                self.scheduleChunk(track)
            }
        }
    }

    /// Read the next 0.5s chunk, wrapping at the loop point.
    /// Returns nil only when no samples could be produced
    /// even after a loop seek (broken file).
    private func readChunk(_ track: Track)
        -> AVAudioPCMBuffer? {
        guard let format = track.format else { return nil }
        var want = Int(track.chunkFrames)
        if track.loopEnd > 0 {
            let remaining = track.loopEnd - track.position
            if remaining <= 0 {
                seekTrack(track, to: track.loopStart)
            } else {
                want = min(want, Int(remaining))
            }
        }
        if let buffer = readSamples(track, frames: want,
                                    format: format) {
            return buffer
        }
        // EOF: wrap to loop start and read again.
        seekTrack(track, to: track.loopStart)
        return readSamples(track, frames: Int(track.chunkFrames),
                           format: format)
    }

    private func seekTrack(_ track: Track, to sample: Int64) {
        track.position = sample
        if let decoder = track.decoder {
            _ = rm_vorbis_seek(decoder, UInt32(
                min(max(sample, 0), Int64(UInt32.max))))
        }
        if let file = track.file {
            file.framePosition = AVAudioFramePosition(sample)
        }
    }

    private func readSamples(_ track: Track, frames: Int,
                             format: AVAudioFormat)
        -> AVAudioPCMBuffer? {
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(frames))
        else { return nil }
        if let decoder = track.decoder {
            let channels = Int(format.channelCount)
            var interleaved = [Int16](
                repeating: 0, count: frames * channels)
            let got = interleaved.withUnsafeMutableBufferPointer {
                rm_vorbis_read(decoder, $0.baseAddress,
                               Int32(frames))
            }
            guard got > 0 else { return nil }
            buffer.frameLength = AVAudioFrameCount(got)
            if let channelsData = buffer.floatChannelData {
                for ch in 0..<channels {
                    let dst = channelsData[ch]
                    for i in 0..<Int(got) {
                        dst[i] = Float(
                            interleaved[i * channels + ch])
                            / 32768.0
                    }
                }
            }
            track.position += Int64(got)
            return buffer
        }
        if let file = track.file {
            do {
                try file.read(
                    into: buffer,
                    frameCount: AVAudioFrameCount(frames))
            } catch {
                return nil
            }
            guard buffer.frameLength > 0 else { return nil }
            track.position += Int64(buffer.frameLength)
            return buffer
        }
        return nil
    }

    // MARK: - One-shots (SE/ME)

    private func playOneShotLocked(kind: String, name: String,
                                   volume: Float,
                                   encryptionKey: String?) {
        let cacheKey = kind + "/" + name
        var buffer = seCache[cacheKey]
        if buffer == nil {
            buffer = decodeOneShot(kind: kind, name: name,
                                   encryptionKey: encryptionKey)
            if let buffer = buffer {
                // Cap the cache: ~64MB of Float32 PCM max,
                // oldest entries dropped wholesale (simple,
                // SE working sets are small).
                seCacheFrames += Int64(buffer.frameLength)
                if seCacheFrames > 16_000_000 ||
                    seCache.count >= 24 {
                    seCache.removeAll()
                    seCacheFrames = Int64(buffer.frameLength)
                }
                seCache[cacheKey] = buffer
            }
        }
        guard let buffer = buffer else {
            log?("native audio \(kind) one-shot FAIL " +
                 "name=\(name)")
            return
        }
        ensureEngineRunning()
        while seNodes.count < 6 {
            let node = AVAudioPlayerNode()
            engine.attach(node)
            seNodes.append(node)
            seNodeFormats.append(nil)
        }
        seRoundRobin = (seRoundRobin + 1) % seNodes.count
        let index = seRoundRobin
        let node = seNodes[index]
        if seNodeFormats[index] != buffer.format {
            if seNodeFormats[index] != nil {
                engine.disconnectNodeOutput(node)
            }
            engine.connect(node, to: engine.mainMixerNode,
                           format: buffer.format)
            seNodeFormats[index] = buffer.format
        }
        node.volume = volume
        node.stop()
        node.scheduleBuffer(buffer, completionHandler: nil)
        node.play()
    }

    private func decodeOneShot(kind: String, name: String,
                               encryptionKey: String?)
        -> AVAudioPCMBuffer? {
        guard let root = rootURL else { return nil }
        let dir = kind == "me" ? "me" : "se"
        for ext in Self.extensionOrder {
            guard let url = resolveAudioFile(
                root: root, kind: dir, name: name, ext: ext)
            else { continue }
            let encrypted = Self.encryptedExts.contains(ext)
            let isOgg = ext == "ogg" || ext == "rpgmvo" ||
                ext == "ogg_"
            if isOgg {
                guard var data = try? Data(contentsOf: url)
                else { continue }
                if encrypted {
                    guard let key = encryptionKey
                            ?? readEncryptionKey(),
                          let decrypted =
                            Self.decryptMVEncrypted(
                                data, keyHex: key)
                    else { continue }
                    data = decrypted
                }
                if let buffer = decodeOggFully(data) {
                    return buffer
                }
                continue
            }
            var fileURL = url
            var temp: URL?
            if encrypted {
                guard let data = try? Data(contentsOf: url),
                      let key = encryptionKey
                        ?? readEncryptionKey(),
                      let decrypted = Self.decryptMVEncrypted(
                        data, keyHex: key) else { continue }
                let plainExt = (ext == "rpgmvm" ||
                                ext == "m4a_") ? "m4a" : ext
                let tempURL = FileManager.default
                    .temporaryDirectory
                    .appendingPathComponent(
                        "rmnative-se-\(UUID().uuidString)" +
                        ".\(plainExt)")
                guard (try? decrypted.write(to: tempURL))
                        != nil else { continue }
                temp = tempURL
                fileURL = tempURL
            }
            defer {
                if let temp = temp {
                    try? FileManager.default.removeItem(at: temp)
                }
            }
            guard let file = try? AVAudioFile(
                    forReading: fileURL),
                  file.length > 0,
                  file.length <= 48_000 * 30,
                  let buffer = AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat,
                    frameCapacity: AVAudioFrameCount(
                        file.length)),
                  (try? file.read(into: buffer)) != nil,
                  buffer.frameLength > 0 else { continue }
            return buffer
        }
        return nil
    }

    private func decodeOggFully(_ data: Data)
        -> AVAudioPCMBuffer? {
        var channels: Int32 = 0
        var sampleRate: Int32 = 0
        var total: UInt32 = 0
        let decoder = data.withUnsafeBytes { raw in
            rm_vorbis_open(
                raw.baseAddress?.assumingMemoryBound(
                    to: UInt8.self),
                Int32(data.count), &channels, &sampleRate,
                &total)
        }
        guard let decoder = decoder, channels > 0,
              sampleRate > 0 else { return nil }
        defer { rm_vorbis_close(decoder) }
        let cap = min(Int64(total > 0 ? total : 48_000 * 10),
                      Int64(sampleRate) * 30)
        guard cap > 0,
              let format = AVAudioFormat(
                standardFormatWithSampleRate: Double(sampleRate),
                channels: AVAudioChannelCount(channels)),
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(cap)),
              let channelsData = buffer.floatChannelData
        else { return nil }
        var written: Int64 = 0
        let chunk = 8192
        var interleaved = [Int16](
            repeating: 0, count: chunk * Int(channels))
        while written < cap {
            let want = min(Int64(chunk), cap - written)
            let got = interleaved.withUnsafeMutableBufferPointer {
                rm_vorbis_read(decoder, $0.baseAddress,
                               Int32(want))
            }
            if got <= 0 { break }
            for ch in 0..<Int(channels) {
                let dst = channelsData[ch]
                for i in 0..<Int(got) {
                    dst[Int(written) + i] = Float(
                        interleaved[i * Int(channels) + ch])
                        / 32768.0
                }
            }
            written += Int64(got)
        }
        guard written > 0 else { return nil }
        buffer.frameLength = AVAudioFrameCount(written)
        return buffer
    }

    // MARK: - File resolution

    /// audio/<kind>/<name>.<ext> under the game root, with
    /// per-component case-insensitive matching (Windows-
    /// authored games) and traversal rejection, mirroring
    /// GameSchemeHandler's rules.
    private func resolveAudioFile(root: URL, kind: String,
                                  name: String,
                                  ext: String) -> URL? {
        var parts = ["audio", kind]
        for part in name.split(separator: "/") {
            let piece = String(part)
            if piece == ".." || piece == "." ||
                piece.isEmpty {
                return nil
            }
            parts.append(piece)
        }
        guard parts.count >= 3 else { return nil }
        parts[parts.count - 1] += "." + ext
        var current = root
        let fm = FileManager.default
        for part in parts {
            let exact = current.appendingPathComponent(part)
            if fm.fileExists(atPath: exact.path) {
                current = exact
                continue
            }
            guard let children = try? fm.contentsOfDirectory(
                atPath: current.path) else { return nil }
            let matches = children.filter {
                $0.lowercased() == part.lowercased()
            }
            guard matches.count == 1,
                  let match = matches.first else { return nil }
            current = current.appendingPathComponent(match)
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: current.path,
                            isDirectory: &isDir),
              !isDir.boolValue else { return nil }
        return current
    }

    private func readEncryptionKey() -> String? {
        guard let root = rootURL else { return nil }
        // data/System.json, case-insensitive components.
        var current = root
        let fm = FileManager.default
        for part in ["data", "System.json"] {
            let exact = current.appendingPathComponent(part)
            if fm.fileExists(atPath: exact.path) {
                current = exact
                continue
            }
            guard let children = try? fm.contentsOfDirectory(
                    atPath: current.path),
                  let match = children.first(where: {
                      $0.lowercased() == part.lowercased()
                  }) else { return nil }
            current = current.appendingPathComponent(match)
        }
        guard let data = try? Data(contentsOf: current),
              let json = try? JSONSerialization.jsonObject(
                with: data) as? [String: Any],
              let key = json["encryptionKey"] as? String,
              !key.isEmpty else { return nil }
        return key
    }

    // MARK: - Evidence logging

    private func positionSummary() -> String {
        tracks.values.sorted { $0.kind < $1.kind }.map {
            "\($0.kind)Pos=\($0.completedFrames)"
        }.joined(separator: " ")
    }

    /// Two seconds after (re)start, log whether playback
    /// position actually advanced -- the native equivalent
    /// of the JS peak check, and the evidence chain that
    /// distinguishes "scheduled" from "audibly playing".
    private func schedulePositionEvidence() {
        let before = tracks.mapValues { $0.completedFrames }
        queue.asyncAfter(deadline: .now() + 2) { [self] in
            guard isActive, !isPausedForBackground else {
                return
            }
            var parts: [String] = []
            for (kind, track) in tracks.sorted(
                by: { $0.key < $1.key }) {
                var renderPos: Int64 = -1
                if let nodeTime = track.node.lastRenderTime,
                   let playerTime = track.node.playerTime(
                    forNodeTime: nodeTime) {
                    renderPos = playerTime.sampleTime
                }
                let advanced = track.completedFrames -
                    (before[kind] ?? 0)
                parts.append(
                    "\(kind) advanced=\(advanced) " +
                    "renderPos=\(renderPos) " +
                    "isPlaying=\(track.node.isPlaying)")
            }
            log?("native audio position check: " +
                 parts.joined(separator: "; ") +
                 " engineRunning=\(engine.isRunning)")
        }
    }
}
