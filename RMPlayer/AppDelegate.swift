import AVFoundation
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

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
    /// the route points nowhere (device v1.13). .playback
    /// without mixWithOthers is intentional (game audio should
    /// not mix under other apps); log where it actually goes.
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
            try session.setCategory(.playback, mode: .default)
        }
        step("activate-playback") { try session.setActive(true) }
        return steps.joined(separator: " ") + " route=" +
            audioRouteDescription()
    }

    @discardableResult
    static func activatePlaybackAudioSession() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default)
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
        .landscape
    }
}
