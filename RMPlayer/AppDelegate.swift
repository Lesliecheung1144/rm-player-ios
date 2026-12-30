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
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = GameViewController()
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        // Re-assert after interruptions (calls, other apps' audio).
        Self.activatePlaybackAudioSession()
    }

    /// Without this the app inherits the ambient audio session, which
    /// the hardware silent switch mutes: WKWebView/WebAudio then runs
    /// and "plays" but nothing is audible (suspected cause of the
    /// silent-game report on 2026-12-30). .playback ignores the
    /// silent switch, like a normal game/video app.
    static func activatePlaybackAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            // Non-fatal: game still runs, audio may follow silent switch.
            NSLog("RMPlayer: audio session setup failed: \(error)")
        }
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        .landscape
    }
}
