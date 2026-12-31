import AVFoundation
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    /// Background audio keep-alive player (v1.18). Device
    /// evidence through v1.17: after backgrounding, the
    /// WebAudio destination route dies (context running,
    /// force restart + fallback direct-to-destination,
    /// output peak still 0) and neither a native session
    /// hard reset nor the fallback player revives it; only
    /// a page reload does. Prevention over rescue: while
    /// backgrounded, loop a near-silent native tone so iOS
    /// keeps the audio session (and with it the WebAudio
    /// output route) alive instead of tearing it down.
    /// Requires UIBackgroundModes=audio in Info.plist.
    /// Under LiveContainer the guest's background mode may
    /// be limited by the host; start/stop results are
    /// logged so a copied diagnostics log shows whether
    /// keep-alive actually held.
    private static var keepAlivePlayer: AVAudioPlayer?
    /// "unknown" | "active" | "failed" | "stopped"
    private(set) static var keepAliveState = "unknown"

    /// 1s of 8kHz mono 16-bit PCM at tiny amplitude,
    /// generated in memory (no bundled asset). Amplitude
    /// is non-zero so iOS treats it as real audio output;
    /// player volume 0.01 keeps it inaudible.
    private static func keepAliveWAVData() -> Data {
        let sampleRate = 8000
        let samples = sampleRate // 1 second, looped
        var data = Data()
        func appendLE32(_ v: UInt32) {
            var x = v.littleEndian
            withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
        }
        func appendLE16(_ v: UInt16) {
            var x = v.littleEndian
            withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
        }
        let dataBytes = UInt32(samples * 2)
        data.append(contentsOf: Array("RIFF".utf8))
        appendLE32(36 + dataBytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        appendLE32(16)                 // fmt chunk size
        appendLE16(1)                  // PCM
        appendLE16(1)                  // mono
        appendLE32(UInt32(sampleRate))
        appendLE32(UInt32(sampleRate * 2)) // byte rate
        appendLE16(2)                  // block align
        appendLE16(16)                 // bits per sample
        data.append(contentsOf: Array("data".utf8))
        appendLE32(dataBytes)
        for i in 0..<samples {
            // ~55Hz sine, amplitude 64/32767: near-silent.
            let v = Int16(64.0 * sin(2.0 * Double.pi * 55.0 *
                                     Double(i) / Double(sampleRate)))
            appendLE16(UInt16(bitPattern: v))
        }
        return data
    }

    /// Start looping the near-silent tone. Returns a log
    /// line; keepAliveState records active/failed.
    @discardableResult
    static func startBackgroundKeepAlive() -> String {
        if let player = keepAlivePlayer, player.isPlaying {
            keepAliveState = "active"
            return "keep-alive already playing"
        }
        _ = activatePlaybackAudioSession()
        do {
            let player = try AVAudioPlayer(data: keepAliveWAVData())
            player.numberOfLoops = -1
            player.volume = 0.01
            player.prepareToPlay()
            let ok = player.play()
            keepAlivePlayer = player
            keepAliveState = ok ? "active" : "failed"
            return "keep-alive start play=\(ok) " +
                "isPlaying=\(player.isPlaying) route=" +
                audioRouteDescription()
        } catch {
            keepAlivePlayer = nil
            keepAliveState = "failed"
            return "keep-alive start FAIL " +
                error.localizedDescription
        }
    }

    /// Stop keep-alive on foreground return. The returned
    /// line includes whether the player was still playing
    /// at hand-back: started-but-not-playing means the
    /// system killed it in the background (e.g. host app
    /// background-mode limits), i.e. keep-alive failed.
    @discardableResult
    static func stopBackgroundKeepAlive() -> String {
        guard let player = keepAlivePlayer else {
            return "keep-alive stop: none running state=" +
                keepAliveState
        }
        let wasPlaying = player.isPlaying
        player.stop()
        keepAlivePlayer = nil
        keepAliveState = wasPlaying ? "stopped" : "failed"
        return "keep-alive stop wasPlaying=\(wasPlaying) " +
            "state=\(keepAliveState)"
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        Self.activatePlaybackAudioSession()
        // LiveContainer guests may not reliably receive
        // applicationDidBecomeActive; notifications are the
        // dependable foreground signal. Interruption-ended (call /
        // other app audio) likewise needs re-activation.
        // Multi-path foreground listening: under LiveContainer the
        // guest's lifecycle notifications may not all fire, so
        // subscribe to every plausible foreground signal; duplicate
        // activations are harmless.
        for name in [UIApplication.didBecomeActiveNotification,
                     UIApplication.willEnterForegroundNotification,
                     UIScene.didActivateNotification,
                     UIScene.willEnterForegroundNotification] {
            NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main) { _ in
                Self.activatePlaybackAudioSessionWithRetries()
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main) { note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey]
                    as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw),
                  type == .ended else { return }
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey]
                as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(
                rawValue: optionsRaw)
            if options.contains(.shouldResume) {
                Self.activatePlaybackAudioSessionWithRetries()
            }
        }
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = GameViewController()
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    func applicationWillTerminate(_ application: UIApplication) {
        // Distinguish a normal quit from a system kill in the next
        // diagnostics header (GameViewController resets this to
        // "unknown" while running; WebContent kills overwrite it).
        UserDefaults.standard.set("normal",
                                  forKey: "lastTerminationReason")
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        // Re-assert after interruptions (calls, other apps' audio).
        Self.activatePlaybackAudioSessionWithRetries()
    }

    /// Current output route for diagnostics: recovery can
    /// complete in JS (isPlaying=true) yet stay inaudible if
    /// the route points nowhere (device v1.13). v2.2 follows
    /// the Empo launcher's session shape: .playback with
    /// .mixWithOthers, so activating our session does not
    /// fight other apps' audio for the route; log where it
    /// actually goes.
    static func audioRouteDescription() -> String {
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs.map {
            "\($0.portType.rawValue):\($0.portName)"
        }
        return "category=\(session.category.rawValue) " +
            "options=\(session.categoryOptions.rawValue) " +
            "outputs=[\(outputs.joined(separator: ","))] " +
            "volume=\(session.outputVolume)"
    }

    /// setActive can transiently fail right at foreground return
    /// while the system is still handing audio back; retry a few
    /// times instead of giving up silently (background-return
    /// silence reported 2026-12-30).
    static func activatePlaybackAudioSessionWithRetries() {
        activatePlaybackAudioSession()
        for delay in [0.5, 1.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                activatePlaybackAudioSession()
            }
        }
    }

    /// Without this the app inherits the ambient audio session, which
    /// the hardware silent switch mutes: WKWebView/WebAudio then runs
    /// and "plays" but nothing is audible (suspected cause of the
    /// silent-game report on 2026-12-30). .playback ignores the
    /// silent switch, like a normal game/video app.
    /// Hard reset for a dead JS destination route (device
    /// v1.16: context running, fallback source direct to
    /// destination, output peak=0, still inaudible). Cycling
    /// deactivate -> ambient -> deactivate -> playback ->
    /// activate forces iOS to rebuild the output route that a
    /// plain setActive(true) re-assert does not. Returns a
    /// step-by-step log line for diagnostics.
    static func hardResetAudioSession() -> String {
        let session = AVAudioSession.sharedInstance()
        var steps: [String] = []
        func step(_ label: String, _ body: () throws -> Void) {
            do { try body(); steps.append(label + "=ok") }
            catch { steps.append(label + "=FAIL:" +
                                 error.localizedDescription) }
        }
        step("deactivate") {
            try session.setActive(
                false, options: .notifyOthersOnDeactivation)
        }
        step("ambient") {
            try session.setCategory(.ambient, mode: .default)
        }
        step("activate-ambient") { try session.setActive(true) }
        step("deactivate2") {
            try session.setActive(
                false, options: .notifyOthersOnDeactivation)
        }
        step("playback") {
            try session.setCategory(.playback, mode: .default,
                                    options: [.mixWithOthers])
        }
        step("activate-playback") { try session.setActive(true) }
        return steps.joined(separator: " ") + " route=" +
            audioRouteDescription()
    }

    @discardableResult
    static func activatePlaybackAudioSession() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default,
                                    options: [.mixWithOthers])
            try session.setActive(true)
            return true
        } catch {
            // Non-fatal: game still runs, audio may follow silent switch.
            NSLog("RMPlayer: audio session setup failed: \(error)")
            return false
        }
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        // Home UI is portrait+landscape; GameViewController
        // narrows to landscape while a game is shown.
        .allButUpsideDown
    }
}
