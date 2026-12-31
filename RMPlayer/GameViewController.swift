import AVFoundation
import Darwin
import UIKit
import WebKit
import UniformTypeIdentifiers

final class GameViewController: UIViewController,
                                UIDocumentPickerDelegate,
                                WKNavigationDelegate,
                                WKScriptMessageHandler {

    private let schemeHandler = GameSchemeHandler()
    private var webView: WKWebView!
    private var menuButton: UIButton!
    private var virtualKeysView: VirtualKeysView!
    var lastCandidate: GameCandidate?
    private var lastPickedFolder: URL?
    private var saveStore: SaveStore?
    private var previousTerminationReason = "unknown"
    private var nativeDiagnostics: [String] = []
    private var audioRecoverySequence = 0
    /// First foreground trigger of the current recovery
    /// cycle; elapsed-to-audible is logged when JS/native
    /// confirms output (v2.4).
    private var audioRecoveryStartedAt: Date?
    private var webContentTerminationCount = 0
    /// Outcome of the most recent background keep-alive:
    /// "unknown" (never backgrounded / manual recovery),
    /// "active" (still playing at foreground hand-back),
    /// "failed" (start failed or system killed it).
    /// Decides prompt-vs-auto-reload when JS still measures
    /// output peak=0 after hard reset + fallback (v1.18).
    private var lastKeepAliveOutcome = "unknown"
    private var keepAliveStartedThisBackground = false
    /// One automatic silent-audio reload per background
    /// cycle, so a still-dead route cannot reload-loop.
    private var autoReloadedThisBackgroundCycle = false
    /// Alerts waiting for the presented-alert slot to free
    /// up. Device v1.17: silent-reload prompt was dropped
    /// outright ("alert busy") while the memory-recovery
    /// alert was up; queue and retry instead of skipping.
    private var pendingAlerts: [(label: String,
                                 alert: UIAlertController)] = []
    private var alertQueueDrainScheduled = false
    // Native overlays (v1.25): JS div overlays kept getting
    // covered by the game canvas after a restart/reload and
    // needed re-toggling. Native views sit above the
    // WKWebView, so nothing in the page can cover them, and
    // their visibility is driven purely by the persisted
    // toggles -- reloads and WebContent kills cannot lose
    // them. JS only feeds data over the rmOverlay bridge.
    private var statsLabel: UILabel!
    private var diagTextView: UITextView!
    private var statsTimer: Timer?
    var isGameRunning = false
    /// v1.26 home UI (游戏库 / 设置 tabs) shown at launch and
    /// from the in-game menu; the game page stays alive
    /// underneath so returning home never loses progress.
    private var homeController: HomeViewController!
    var homeVisible = true
    /// Root of the currently selected game (restored at
    /// launch or picked), even before it is started.
    var currentGameRoot: URL?
    var pageLoaded = false
    private var lastJSFps: Int?
    private var lastJSFpsAt: Date?
    private var lastJSCacheMB: Double?
    private var lastJSCanvasMB: Double?

    var virtualKeysEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "virtualKeysEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "virtualKeysEnabled") }
    }

    var fpsEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "fpsEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "fpsEnabled") }
    }

    /// Three-tier render quality (v1.25): 0 = original,
    /// 1 = low (960x540 canvas budget), 2 = ultra-low
    /// (640x360 budget + tighter cache/GC tiers in JS).
    /// Migrates the old lowResEnabled bool on first read:
    /// true -> low, false/absent -> original. The legacy
    /// key is kept in sync so a downgrade to <=1.24 still
    /// honours low/ultra as plain low-res.
    var resolutionMode: Int {
        get {
            let defaults = UserDefaults.standard
            if let stored = defaults.object(
                forKey: "resolutionMode") as? Int {
                return min(max(stored, 0), 2)
            }
            let migrated = defaults.bool(
                forKey: "lowResEnabled") ? 1 : 0
            defaults.set(migrated, forKey: "resolutionMode")
            return migrated
        }
        set {
            let mode = min(max(newValue, 0), 2)
            UserDefaults.standard.set(mode,
                                      forKey: "resolutionMode")
            UserDefaults.standard.set(mode > 0,
                                      forKey: "lowResEnabled")
        }
    }

    private var lowResEnabled: Bool { resolutionMode > 0 }

    var resolutionModeName: String {
        switch resolutionMode {
        case 1: return "低清 960×540"
        case 2: return "超低清 640×360"
        default: return "原画"
        }
    }

    /// Keep the screen awake while a game runs (v1.25).
    /// Default ON: a long CG/dialogue with no touches used
    /// to dim/lock the phone mid-scene.
    var keepAwakeEnabled: Bool {
        get {
            UserDefaults.standard.object(
                forKey: "keepAwakeEnabled") as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(newValue,
                                      forKey: "keepAwakeEnabled")
        }
    }

    var diagEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "diagEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "diagEnabled") }
    }

    /// Strip porter-added cheat menus (cheat/zzz_ scripts) at serve
    /// time. Default ON; can be turned off to compare behaviour.
    var disableCheatMenuEnabled: Bool {
        get {
            UserDefaults.standard.object(forKey: "disableCheatMenuEnabled")
                as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(newValue,
                                      forKey: "disableCheatMenuEnabled")
        }
    }

    /// Display scaling (v1.26): 0 = 适配 (aspect-fit,
    /// default), 1 = 铺满 (aspect-fill/crop), 2 = 拉伸
    /// (stretch), 3 = 原始 (engine's own scaling, which
    /// left some MZ games as a small centred block).
    var displayScaleMode: Int {
        get {
            let stored = UserDefaults.standard.object(
                forKey: "displayScaleMode") as? Int ?? 0
            return min(max(stored, 0), 3)
        }
        set {
            UserDefaults.standard.set(min(max(newValue, 0), 3),
                                      forKey: "displayScaleMode")
        }
    }

    var displayScaleModeName: String {
        ["适配", "铺满", "拉伸", "原始"][displayScaleMode]
    }

    /// Background audio strategy (v2.2, after studying the
    /// Empo launcher's MV/MZ core): 0 = 标准暂停 (default):
    /// proactively suspend the WebAudio contexts and pause
    /// media when leaving the foreground, no native
    /// keep-alive tone; resume on return. 1 = 保活 (legacy
    /// v1.18-v2.1): loop a near-silent native tone while
    /// backgrounded. Device evidence through v2.1: with
    /// keep-alive the context returns "running" but output
    /// peak stays 0; Empo never holds the session open and
    /// instead suspends cleanly before iOS tears the route
    /// down, so the clean suspend is now the default and
    /// keep-alive stays as a fallback setting.
    var audioBackgroundStrategy: Int {
        get {
            let stored = UserDefaults.standard.object(
                forKey: "audioBackgroundStrategy") as? Int ?? 0
            return min(max(stored, 0), 1)
        }
        set {
            UserDefaults.standard.set(min(max(newValue, 0), 1),
                                      forKey: "audioBackgroundStrategy")
        }
    }

    var audioBackgroundStrategyName: String {
        audioBackgroundStrategy == 1
            ? "保活（旧）" : "标准暂停"
    }

    /// Native audio fallback (v2.3): when the WebAudio
    /// output route in WebContent is dead (peak=0 after
    /// hard reset, device v2.2), BGM/BGS/SE move to a
    /// native AVAudioEngine player. Default auto-on;
    /// turning it off restores the JS-only chain
    /// (JS fallback, then reload prompt).
    var nativeAudioFallbackEnabled: Bool {
        get {
            UserDefaults.standard.object(
                forKey: "nativeAudioFallbackEnabled")
                as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(
                newValue,
                forKey: "nativeAudioFallbackEnabled")
            webView?.evaluateJavaScript(
                "window.__rmSetNativeAudioEnabled && " +
                "window.__rmSetNativeAudioEnabled(" +
                "\(newValue ? "true" : "false"));",
                completionHandler: nil)
            if !newValue {
                nativeAudio.stopAll(why: "setting off")
            }
        }
    }

    /// Remember per game that only native takeover
    /// recovers sound after backgrounding (v2.4), so the
    /// next foreground return skips sampling + hard reset.
    var nativeAudioMemoryEnabled: Bool {
        get { NativeAudioMemory.isEnabled() }
        set {
            NativeAudioMemory.setEnabled(newValue)
            recordNativeDiagnostic(
                "native audio memory setting -> " +
                (newValue ? "on" : "off"))
        }
    }

    var nativeAudioMemoryCount: Int {
        NativeAudioMemory.count()
    }

    func clearNativeAudioMemory() {
        let n = NativeAudioMemory.clearAll()
        recordNativeDiagnostic(
            "native audio memory cleared (\(n) games)")
    }

    /// Library diagnostics (cover load outcome etc.) go
    /// into the same native log the user can copy.
    func noteLibraryDiagnostic(_ line: String) {
        recordNativeDiagnostic(line)
    }

    let nativeAudio = NativeAudioFallbackPlayer()

    var appVersionText: String {
        let version = Bundle.main.infoDictionary?[
            "CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?[
            "CFBundleVersion"] as? String ?? "?"
        return "RM Player v\(version) (\(build))"
    }

    override var prefersStatusBarHidden: Bool { !homeVisible }
    override var prefersHomeIndicatorAutoHidden: Bool {
        !homeVisible
    }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        // Home UI works in portrait and landscape (Apple
        // native lists); the game itself stays landscape.
        homeVisible ? .allButUpsideDown : .landscape
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        // Capture how the previous run ended, then mark this run
        // "unknown" while it is alive: a normal app termination
        // overwrites it with "normal" (AppDelegate), a WebContent
        // kill overwrites it with "webcontent-killed" below, and
        // anything else (system kills the whole app) stays unknown.
        previousTerminationReason =
            UserDefaults.standard.string(forKey: "lastTerminationReason")
            ?? "unknown"
        UserDefaults.standard.set("unknown", forKey: "lastTerminationReason")
        buildWebView()
        NotificationCenter.default.addObserver(
            self, selector: #selector(appWillResignActive),
            name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil)
        // Multi-path foreground listening: under LiveContainer the
        // guest's UIApplication notifications may never fire and the
        // WKWebView may be frozen, so also listen to scene/window
        // signals. Every trigger is logged into the diagnostics log
        // (via JS) so a copied log shows which path fired, if any.
        let foregroundSignals: [(Notification.Name, String)] = [
            (UIApplication.didBecomeActiveNotification,
             "native-didBecomeActive"),
            (UIApplication.willEnterForegroundNotification,
             "native-willEnterForeground"),
            (UIScene.didActivateNotification, "native-sceneDidActivate"),
            (UIScene.willEnterForegroundNotification,
             "native-sceneWillEnterForeground"),
            (UIWindow.didBecomeKeyNotification, "native-windowDidBecomeKey"),
        ]
        for (name, reason) in foregroundSignals {
            NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleAudioRecovery(reason: reason)
            }
        }
        nativeAudio.log = { [weak self] line in
            DispatchQueue.main.async {
                self?.recordNativeDiagnostic(line)
            }
        }
        buildMenuButton()
        buildVirtualKeys()
        buildNativeOverlays()
        buildHome()
        applyKeepAwake()

        // v1.26: launch lands on the home UI （游戏库 / 设置）.
        // A restored game is one tap away on the 游戏库 tab
        // instead of auto-starting.
        if let root = GameStore.shared.restoreGameRoot(),
           FileManager.default.fileExists(
               atPath: root.appendingPathComponent("index.html").path) {
            refreshRestoredDiagnostics(root: root)
            currentGameRoot = root
        }
        showHome()
        homeController.refresh()
    }

    // MARK: - Web view

    private func buildWebView() {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(schemeHandler, forURLScheme: GameSchemeHandler.scheme)
        config.websiteDataStore = .default() // persistent saves (localStorage/IndexedDB)
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        // JS -> native bridge for copying the diagnostics log
        // (WKWebView clipboard access is unreliable; native pasteboard
        // always works).
        config.userContentController.add(self, name: "rmCopyLog")
        // JS -> native bridge for large-capacity saves (localStorage
        // shim backed by per-game native files; see SaveBridge.swift).
        config.userContentController.add(self, name: "rmSave")
        // JS -> native bridge for audio recovery: JS asks native to
        // re-activate the AVAudioSession before each resume retry
        // and again after a successful resume (device hand-back
        // needs both sides, in order).
        config.userContentController.add(self, name: "rmAudio")
        // JS -> native bridge for the native FPS/memory label
        // and diagnostics overlay (v1.25; see buildNativeOverlays).
        config.userContentController.add(self, name: "rmOverlay")

        webView = WKWebView(frame: view.bounds, configuration: config)
        refreshUserScripts()
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.backgroundColor = .black
        webView.isOpaque = true
        webView.navigationDelegate = self
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.pinchGestureRecognizer?.isEnabled = false
        webView.scrollView.delaysContentTouches = false
        view.addSubview(webView)
    }

    /// Rebuilds the document-start user script from current settings so
    /// FPS / low-res defaults apply on the next page load.
    /// Wrap one injected script segment in its own try/catch with a
    /// completion marker, so a failure in one segment (vorbis /
    /// save / bootstrap / cheat) cannot silently kill the others
    /// and the diagnostics log shows exactly which segment failed
    /// and why (2026-12-30: bootstrap SyntaxError killed virtual
    /// keys, overlays, audio recovery and the compat shim, with
    /// only "Script error" in the log).
    private static func wrappedScript(name: String,
                                      source: String) -> String {
        "(function() { try {\n" + source + "\n" +
        "window.__rmScriptOK = window.__rmScriptOK || {}; " +
        "window.__rmScriptOK['\(name)'] = true; " +
        "if (window.__rmDiag) window.__rmDiag('\(name) ok'); " +
        "} catch (e) { " +
        "window.__rmScriptErrors = window.__rmScriptErrors || {}; " +
        "window.__rmScriptErrors['\(name)'] = " +
        "String((e && e.stack) || e); " +
        "if (window.__rmDiag) window.__rmDiag(" +
        "'\(name) FAIL ' + window.__rmScriptErrors['\(name)'], " +
        "'error'); " +
        "if (window.console && console.error) " +
        "console.error('\(name) FAIL', e); } })();"
    }

    private func refreshUserScripts() {
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        // Ogg Vorbis decodeAudioData polyfill must hook prototypes
        // before any game script creates an AudioContext.
        controller.addUserScript(
            WKUserScript(source: Self.wrappedScript(
                             name: "vorbis",
                             source: VorbisAudioJS.script),
                         injectionTime: .atDocumentStart,
                         forMainFrameOnly: true))
        // Save bridge: preload this game's KV, then install the
        // localStorage shim, all before game scripts run.
        if let store = saveStore {
            for source in store.preloadScripts() {
                controller.addUserScript(
                    WKUserScript(source: Self.wrappedScript(
                                 name: "save-preload",
                                 source: source),
                                 injectionTime: .atDocumentStart,
                                 forMainFrameOnly: true))
            }
            controller.addUserScript(
                WKUserScript(source: Self.wrappedScript(
                             name: "save-bridge",
                             source: SaveBridgeJS.script),
                             injectionTime: .atDocumentStart,
                             forMainFrameOnly: true))
        }
        controller.addUserScript(
            WKUserScript(source: Self.wrappedScript(
                              name: "bootstrap",
                              source: Self.bootstrapJS(
                              fps: fpsEnabled,
                              resolutionMode: resolutionMode,
                              displayScaleMode: displayScaleMode,
                              diag: diagEnabled,
                              physicalMemoryMB: Int(
                                  ProcessInfo.processInfo.physicalMemory
                                  / 1_048_576),
                              imageFileCount: lastCandidate?
                                  .subdirCounts["img"]
                                  ?? UserDefaults.standard.integer(
                                      forKey: "lastImageFileCount"),
                              previousTermination:
                                  previousTerminationReason)),
                         injectionTime: .atDocumentStart,
                         forMainFrameOnly: true))
        // Shell cheat menu overlay: defines __rmOpenCheatMenu only;
        // nothing is shown until the user picks it in the shell menu.
        controller.addUserScript(
            WKUserScript(source: Self.wrappedScript(
                             name: "cheat",
                             source: CheatMenuJS.script),
                         injectionTime: .atDocumentStart,
                         forMainFrameOnly: true))
    }

    /// Injected before game scripts run: low-res DPR clamp, viewport/
    /// scroll locks, audio unlock on first touch, MZ/MV focus patch,
    /// virtual-key bridge, FPS overlay.
    static func bootstrapJS(fps: Bool,
                                    resolutionMode: Int,
                                    displayScaleMode: Int,
                                    diag: Bool,
                                    physicalMemoryMB: Int,
                                    imageFileCount: Int,
                                    previousTermination: String,
                                    nativeAudioEnabled: Bool = true) -> String {
        // RAW string: the JS below contains backslash
        // escapes like split('\n'). In a plain Swift multiline
        // string, \n becomes a literal newline inside the JS
        // single-quoted string -> SyntaxError for the WHOLE
        // bootstrap (device 2026-12-30 v1.11: Script error at
        // start, __rmResumeAudio/__rmKey/__rmSetFps all missing,
        // virtual keys + overlays + audio recovery + compat
        // shim all dead). Other injected scripts already use
        // raw strings; bootstrap was the odd one out.
        #"""
    (function() {
      // Idempotent: native overlay toggles re-evaluate this script
      // as a fallback if __rmSetFps/__rmSetDiag are missing in the
      // live page (2026-12-30: toggles silently did nothing).
      if (window.__rmBootstrapInstalled) return;
      window.__rmBootstrapInstalled = true;
      try {
      var __rmFpsDefault = \#(fps ? "true" : "false");
      var __rmResolutionMode = \#(resolutionMode);
      var __rmLowRes = __rmResolutionMode > 0;
      var __rmUltraLowRes = __rmResolutionMode >= 2;
      var __rmDiagDefault = \#(diag ? "true" : "false");
      var __rmDisplayScaleMode = \#(displayScaleMode);
      var __rmPhysicalMemoryMB = \#(physicalMemoryMB);
      var __rmImageFileCount = \#(imageFileCount);
      var __rmPreviousTermination = "\#(previousTermination)";
      var __rmNativeAudioEnabled =
        \#(nativeAudioEnabled ? "true" : "false");
      // Plugin empty-parameter guard: some plugins JSON.parse a
      // parameter that is empty/missing in web mode and the whole
      // game dies at boot (device 2026-12-30 MZ game:
      // PANDA_ProgressTextWindow JSON Parse error Unexpected EOF;
      // then ProgressText.unshift on {} in v1.19, then
      // WindowBackImage data.FontFace.replace on [] in v1.20).
      // Missing parameters have no single safe shape: plugins
      // expect an array of structs, a struct, a string, or a
      // number, sometimes all in one call chain. So empty input
      // returns a universal compat proxy (below). Valid JSON is
      // untouched; invalid JSON still throws (aggregated log) so
      // real data corruption stays visible.
      //
      // v1.22 narrowing: the proxy must NOT leak into
      // PluginCommonBase parameter conversion. Its
      // convertParameter probe-parses every parameter value and
      // relies on JSON.parse('') throwing to keep an unset field
      // as '' (falsy). Returning the proxy turned unset struct
      // fields (e.g. WindowBackImage FontFace) into a truthy
      // value with no replace method after conversion, bypassing
      // the plugin's own `if (data.FontFace)` guard and crashing
      // at boot on device (v1.20 [] and v1.21 proxy alike). So
      // when the call stack shows parameter conversion, empty
      // input keeps native behaviour (throws); only plugins
      // parsing empty input directly get the compat proxy.
      if (!window.__rmJsonParseGuard) {
        window.__rmJsonParseGuard = true;
        var __rmNativeJsonParse = JSON.parse;
        var __rmJsonEmptyWarns = 0;
        var __rmJsonInvalidCount = 0;
        var __rmJsonParamBypassCount = 0;
        // Top caller frame (file:line) from a stack string, for
        // diagnostics: which plugin parsed empty input. Skips
        // this guard's own frames; truncated so logs stay short.
        var __rmJsonCallerFrame = function(stack) {
          var lines = String(stack || '').split('\n');
          for (var i = 0; i < lines.length; i++) {
            var line = lines[i].trim();
            if (!line || line === 'Error' ||
                line.indexOf('__rmJsonCallerFrame') >= 0 ||
                line.indexOf('__rmJsonParseGuardFn') >= 0 ||
                line.indexOf('JSON.parse') >= 0) {
              continue;
            }
            if (line.indexOf('at ') === 0) line = line.slice(3);
            return line.slice(0, 120);
          }
          return 'unknown';
        };
        var __rmCompatStringMethods = {
          replace: 1, replaceAll: 1, split: 1, trim: 1,
          trimStart: 1, trimEnd: 1, toUpperCase: 1,
          toLowerCase: 1, charAt: 1, charCodeAt: 1,
          codePointAt: 1, substring: 1, substr: 1, slice: 1,
          indexOf: 1, lastIndexOf: 1, includes: 1,
          startsWith: 1, endsWith: 1, match: 1, matchAll: 1,
          search: 1, padStart: 1, padEnd: 1, repeat: 1,
          concat: 1, normalize: 1, localeCompare: 1,
          toFixed: 1, toPrecision: 1, toExponential: 1
        };
        var __rmCompatIterMethods = {
          forEach: 1, map: 1, filter: 1, find: 1,
          findIndex: 1, some: 1, every: 1, reduce: 1,
          reduceRight: 1
        };
        // Nested compat value: a callable Proxy. Any property
        // access returns another compat value, so chains like
        // data.FontFace.replace(...) and data.foo.bar() cannot
        // throw; string methods delegate to '', numeric
        // conversion is 0, string conversion is '', and
        // JSON.stringify yields "". 'then' is undefined so the
        // value is never mistaken for a Promise. Iteration and
        // forEach/map yield exactly one default element, while
        // length stays 0: iteration consumers get a default
        // struct to read fields from, length-check consumers
        // still see "no entries" and use their own defaults.
        var __rmMakeCompatValue = function() {
          var store = {};
          var children = {};
          var element = null;
          var returnValue = null;
          var elem = function() {
            if (!element) element = __rmMakeCompatValue();
            return element;
          };
          var child = function(prop) {
            if (!children[prop]) {
              children[prop] = __rmMakeCompatValue();
            }
            return children[prop];
          };
          var proxy = new Proxy(function() {}, {
            apply: function() {
              if (!returnValue) {
                returnValue = __rmMakeCompatValue();
              }
              return returnValue;
            },
            construct: function() {
              if (!returnValue) {
                returnValue = __rmMakeCompatValue();
              }
              return returnValue;
            },
            get: function(target, prop) {
              if (prop === 'then') return undefined;
              if (prop === Symbol.toPrimitive) {
                return function(hint) {
                  return hint === 'number' ? 0 : '';
                };
              }
              if (prop === Symbol.iterator) {
                return function() {
                  var done = false;
                  return { next: function() {
                    if (done) return { done: true };
                    done = true;
                    return { value: elem(), done: false };
                  } };
                };
              }
              if (prop === Symbol.toStringTag) return 'Object';
              if (typeof prop === 'symbol') return undefined;
              if (prop === 'prototype') return target.prototype;
              if (Object.prototype.hasOwnProperty.call(store, prop)) {
                return store[prop];
              }
              if (prop === 'toString' || prop === 'valueOf') {
                return function() { return ''; };
              }
              if (prop === 'toJSON') {
                return function() { return ''; };
              }
              if (prop === 'length') return 0;
              if (prop === 'name') return '';
              if (__rmCompatIterMethods[prop]) {
                return function() {
                  return [elem()][prop].apply([elem()], arguments);
                };
              }
              if (prop === 'slice' || prop === 'concat') {
                return function() { return [elem()]; };
              }
              if (prop === 'join') {
                return function() { return ''; };
              }
              if (prop === 'includes') {
                return function() { return false; };
              }
              if (prop === 'indexOf' || prop === 'lastIndexOf') {
                return function() { return -1; };
              }
              if (prop === 'push' || prop === 'unshift') {
                return function() { return 1; };
              }
              if (prop === 'pop' || prop === 'shift') {
                return function() { return elem(); };
              }
              if (__rmCompatStringMethods[prop]) {
                return function() {
                  var fn = ''[prop];
                  return typeof fn === 'function'
                    ? fn.apply('', arguments) : '';
                };
              }
              if (/^(0|[1-9][0-9]*)$/.test(prop)) return elem();
              return child(prop);
            },
            set: function(target, prop, value) {
              store[prop] = value;
              return true;
            },
            has: function(target, prop) {
              return prop !== 'then';
            }
          });
          return proxy;
        };
        // Root compat value: a real Array (Array.isArray passes,
        // unshift/push/forEach/length behave) wrapped in a
        // Proxy. length is honestly 0 and JSON.stringify is
        // "[]", but iteration/forEach/map over the empty root
        // yield one default element so struct-field reads in
        // the callback (data.FontFace.replace) cannot throw.
        // Arbitrary property access returns a nested compat
        // value; assignments are stored and read back.
        var __rmMakeCompatRoot = function() {
          var store = {};
          var children = {};
          var element = __rmMakeCompatValue();
          var target = [];
          var child = function(prop) {
            if (!children[prop]) {
              children[prop] = __rmMakeCompatValue();
            }
            return children[prop];
          };
          var proxy = new Proxy(target, {
            get: function(t, prop) {
              if (prop === 'then') return undefined;
              if (prop === Symbol.toPrimitive) {
                return function(hint) {
                  return hint === 'number' ? 0 : '';
                };
              }
              if (prop === Symbol.iterator) {
                return function() {
                  var items = t.length ? t.slice() : [element];
                  return items[Symbol.iterator]();
                };
              }
              if (prop === Symbol.toStringTag) return 'Array';
              if (typeof prop === 'symbol') return undefined;
              if (prop === 'length') return t.length;
              if (Object.prototype.hasOwnProperty.call(store, prop)) {
                return store[prop];
              }
              if (prop === 'toString' || prop === 'valueOf') {
                return function() { return ''; };
              }
              if (prop === 'toJSON') {
                return function() { return t.slice(); };
              }
              if (/^(0|[1-9][0-9]*)$/.test(prop)) {
                var idx = Number(prop);
                return idx < t.length ? t[idx] : element;
              }
              if (t.length === 0 && __rmCompatIterMethods[prop]) {
                return function() {
                  return [element][prop].apply([element], arguments);
                };
              }
              if (typeof Array.prototype[prop] === 'function') {
                return function() {
                  return Array.prototype[prop].apply(proxy, arguments);
                };
              }
              if (__rmCompatStringMethods[prop]) {
                return function() {
                  var fn = ''[prop];
                  return typeof fn === 'function'
                    ? fn.apply('', arguments) : '';
                };
              }
              return child(prop);
            },
            set: function(t, prop, value) {
              if (prop === 'length') {
                t.length = value;
                return true;
              }
              if (typeof prop === 'string' &&
                  /^(0|[1-9][0-9]*)$/.test(prop)) {
                t[Number(prop)] = value;
                return true;
              }
              store[prop] = value;
              return true;
            },
            has: function(t, prop) {
              return prop !== 'then';
            }
          });
          return proxy;
        };
        JSON.parse = function __rmJsonParseGuardFn(text, reviver) {
          if (text === undefined || text === null ||
              (typeof text === 'string' && text.trim() === '')) {
            var stack = '';
            try { stack = (new Error()).stack || ''; } catch (e) {}
            // Parameter conversion (PluginCommonBase) must see
            // the native throw so unset fields stay '' (see
            // v1.22 note above); do not hand it the proxy.
            if (/PluginCommonBase\.js|createParameter|convertParameter|PluginManagerEx/.test(stack)) {
              __rmJsonParamBypassCount++;
              if ((__rmJsonParamBypassCount === 1 ||
                   __rmJsonParamBypassCount % 100 === 0) &&
                  window.__rmDiag) {
                window.__rmDiag('JSON.parse empty input -> native ' +
                  'throw (param-conversion bypass x' +
                  __rmJsonParamBypassCount + ', aggregated) caller=' +
                  __rmJsonCallerFrame(stack), 'warn');
              }
              return __rmNativeJsonParse.call(JSON, text, reviver);
            }
            if (__rmJsonEmptyWarns < 5 && window.__rmDiag) {
              __rmJsonEmptyWarns++;
              window.__rmDiag('JSON.parse empty input -> compat ' +
                'proxy (universal plugin parameter guard) caller=' +
                __rmJsonCallerFrame(stack), 'warn');
            }
            return __rmMakeCompatRoot();
          }
          try {
            return __rmNativeJsonParse.call(JSON, text, reviver);
          } catch (e) {
            // Plugins routinely probe-parse plain strings; logging
            // each one flooded the log (v1.19 device). Aggregate:
            // first, then every 100th.
            __rmJsonInvalidCount++;
            if ((__rmJsonInvalidCount === 1 ||
                 __rmJsonInvalidCount % 100 === 0) && window.__rmDiag) {
              window.__rmDiag('JSON.parse invalid input rethrown x' +
                __rmJsonInvalidCount + ' (aggregated): ' +
                String(text).slice(0, 80), 'warn');
            }
            throw e;
          }
        };
      }
      if (window.__rmDiag) {
        window.__rmDiag('shell: previous termination=' +
          __rmPreviousTermination + ' physicalMemoryMB=' +
          __rmPhysicalMemoryMB + ' imgFiles=' + __rmImageFileCount +
          ' resolutionMode=' + __rmResolutionMode);
      }

      // Low-res mode: clamp devicePixelRatio to 1 before any game
      // script reads it, so canvas backing stores stay at logical
      // resolution instead of 2x/3x. CSS layout and touch coordinates
      // are in CSS pixels either way, so aspect and input are intact.
      if (__rmLowRes) {
        try {
          Object.defineProperty(window, 'devicePixelRatio', {
            get: function() { return 1; }, configurable: true
          });
          if (window.__rmDiag) {
            window.__rmDiag((__rmUltraLowRes ? 'ultra-low-res'
                             : 'low-res') +
              ': devicePixelRatio clamped to 1');
          }
        } catch (e) {
          if (window.__rmDiag) {
            window.__rmDiag('low-res DPR clamp FAIL ' + e, 'error');
          }
        }
        // If the engine still created a >1x Pixi renderer, drop it to
        // 1x and resize back to the logical size (MV: Graphics._renderer,
        // MZ: Graphics._app.renderer). Guarded; no-op when already 1x.
        var resTries = 0;
        var resTimer = setInterval(function() {
          resTries++;
          try {
            var r = (window.Graphics && Graphics._app && Graphics._app.renderer) ||
                    (window.Graphics && Graphics._renderer) || null;
            if (r && r.resolution > 1 && Graphics.width && Graphics.height) {
              r.resolution = 1;
              r.resize(Graphics.width, Graphics.height);
              clearInterval(resTimer);
            } else if (r) {
              clearInterval(resTimer);
            }
          } catch (e) { clearInterval(resTimer); }
          if (resTries > 200) clearInterval(resTimer);
        }, 100);
      }

      try {
        var __rmViewportContent =
          'width=device-width, initial-scale=1, maximum-scale=1, ' +
          'user-scalable=no, viewport-fit=cover';
        function __rmFixViewport() {
          try {
            var metas = document.querySelectorAll('meta[name=viewport]');
            if (!metas.length) {
              var meta = document.createElement('meta');
              meta.name = 'viewport';
              (document.head || document.documentElement).appendChild(meta);
              metas = [meta];
            }
            for (var i = 0; i < metas.length; i++) {
              if (metas[i].content !== __rmViewportContent) {
                metas[i].content = __rmViewportContent;
              }
            }
          } catch (e) {}
        }
        __rmFixViewport();
        // The game's own viewport meta is parsed after this
        // document-start script and would override ours (dropping
        // viewport-fit=cover, making env(safe-area-inset-*) read 0);
        // re-assert once parsing finishes.
        document.addEventListener('DOMContentLoaded', __rmFixViewport);
        window.addEventListener('load', __rmFixViewport);
        var style = document.createElement('style');
        // Canvas fit is the engine's job: MV/MZ scale their canvas
        // by min(vw/width, vh/height) and center it, so a 4:3-ish
        // game fills the height with side bars (no stretching).
        // The shell only guarantees html/body cover the full
        // viewport and never overrides canvas size/position.
        style.textContent = 'html,body{margin:0;padding:0;width:100%;height:100%;overflow:hidden;background:#000;' +
          '-webkit-user-select:none;-webkit-touch-callout:none;touch-action:none;}';
        (document.head || document.documentElement).appendChild(style);
      } catch (e) {}
      // Display scaling (v1.26). Device screenshot
      // 2026-12-31: an MZ game rendered as a small centred
      // block with large black borders on every side --
      // the engine/plugin realScale never filled the
      // screen. Modes: 0 fit (aspect, max size, default),
      // 1 fill (aspect, crop), 2 stretch, 3 original
      // (engine scaling untouched). Only the canvas CSS
      // box changes; logical size, backing store and
      // Bitmap dimensions are untouched.
      function __rmDisplayScaleCalc(mode, vw, vh, gw, gh) {
        if (!vw || !vh || !gw || !gh) return null;
        if (mode === 3) return null;
        if (mode === 2) {
          return { w: vw, h: vh, scaleX: vw / gw,
                   scaleY: vh / gh };
        }
        var sc = (mode === 1)
          ? Math.max(vw / gw, vh / gh)
          : Math.min(vw / gw, vh / gh);
        return { w: Math.round(gw * sc),
                 h: Math.round(gh * sc),
                 scaleX: sc, scaleY: sc };
      }
      window.__rmDisplayScaleCalc = __rmDisplayScaleCalc;
      var __rmDisplayModeNames = ['fit', 'fill', 'stretch',
                                  'original'];
      var __rmDisplayLogSig = '';
      // Viewport size sources (v2.1): under
      // LiveContainer window.innerWidth can report a
      // smaller guest viewport than the visible area,
      // leaving the canvas a small block in the
      // top-left (Leslie v2.0 LC screenshot) while the
      // signed build is correct. Native sends the real
      // web-view bounds (CSS px); trust that first,
      // then visualViewport / documentElement, then
      // innerWidth. All sources are logged so the next
      // device log shows which one lied.
      var __rmNativeViewport = null;
      window.__rmSetNativeViewport = function(w, h) {
        if (w > 0 && h > 0) {
          var changed = !__rmNativeViewport ||
            Math.abs(__rmNativeViewport.w - w) > 1 ||
            Math.abs(__rmNativeViewport.h - h) > 1;
          __rmNativeViewport = { w: w, h: h };
          if (changed) {
            __rmDisplayLogSig = '';
            __rmApplyDisplayScale('native-viewport');
          }
        }
        return __rmNativeViewport;
      };
      function __rmViewportSize() {
        var vv = window.visualViewport;
        var de = document.documentElement;
        var src = {
          inner: [window.innerWidth, window.innerHeight],
          visual: vv ? [Math.round(vv.width),
                        Math.round(vv.height)] : null,
          doc: de ? [de.clientWidth, de.clientHeight]
                  : null,
          screen: window.screen
            ? [window.screen.width, window.screen.height]
            : null,
          native: __rmNativeViewport
            ? [__rmNativeViewport.w, __rmNativeViewport.h]
            : null
        };
        var pick = src.native || src.visual || src.doc ||
          src.inner;
        // Cross-check: a source much smaller than the
        // largest landscape candidate is a guest-window
        // lie; prefer the largest plausible landscape
        // size when native is unknown.
        if (!src.native) {
          [src.inner, src.visual, src.doc].forEach(
            function(c) {
              if (c && c[0] > c[1] && pick &&
                  c[0] * c[1] > pick[0] * pick[1] * 1.2) {
                pick = c;
              }
            });
        }
        return { w: pick[0], h: pick[1], src: src };
      }
      window.__rmViewportSize = __rmViewportSize;
      var __rmOrigPageToCanvas = null;
      function __rmGameCanvas() {
        try {
          return (window.Graphics && Graphics._canvas) ||
            document.querySelector('canvas');
        } catch (e) { return null; }
      }
      // Touch mapping must follow the CSS box we set.
      // MZ already converts via getBoundingClientRect,
      // but MV divides by Graphics._realScale, which no
      // longer matches the displayed size once we resize
      // the CSS box -- taps would land offset. Patch both
      // to the rect-ratio formula while scaling is active
      // (identical to the engine result when unscaled);
      // restore the originals in original mode.
      function __rmPatchPageToCanvas() {
        try {
          var g = window.Graphics;
          if (!g || typeof g.pageToCanvasX !== 'function') {
            return;
          }
          if (g.pageToCanvasX.__rmRectPatched) return;
          if (!__rmOrigPageToCanvas) {
            __rmOrigPageToCanvas = { x: g.pageToCanvasX,
                                     y: g.pageToCanvasY };
          }
          var px = function(x) {
            var c = __rmGameCanvas();
            if (!c) return x;
            var r = c.getBoundingClientRect();
            if (!r.width) return x;
            return Math.round((x - r.left) *
              ((g.width || r.width) / r.width));
          };
          var py = function(y) {
            var c = __rmGameCanvas();
            if (!c) return y;
            var r = c.getBoundingClientRect();
            if (!r.height) return y;
            return Math.round((y - r.top) *
              ((g.height || r.height) / r.height));
          };
          px.__rmRectPatched = true;
          py.__rmRectPatched = true;
          g.pageToCanvasX = px;
          g.pageToCanvasY = py;
        } catch (e) {}
      }
      function __rmRestorePageToCanvas() {
        try {
          var g = window.Graphics;
          if (g && __rmOrigPageToCanvas) {
            g.pageToCanvasX = __rmOrigPageToCanvas.x;
            g.pageToCanvasY = __rmOrigPageToCanvas.y;
          }
        } catch (e) {}
      }
      function __rmApplyDisplayScale(reason) {
        try {
          var canvas = __rmGameCanvas();
          if (!canvas) return 'no-canvas';
          var g = window.Graphics || {};
          var gw = g.width || g._width || canvas.width;
          var gh = g.height || g._height || canvas.height;
          var vp = __rmViewportSize();
          var vw = vp.w, vh = vp.h;
          var mode = __rmDisplayScaleMode;
          var st = canvas.style;
          if (mode === 3) {
            ['width', 'height', 'position', 'left', 'top',
             'transform', 'margin', 'max-width',
             'max-height'].forEach(function(prop) {
              st.removeProperty(prop);
            });
            __rmRestorePageToCanvas();
            var sig3 = 'original ' + vw + 'x' + vh + ' ' +
              gw + 'x' + gh;
            if (sig3 !== __rmDisplayLogSig) {
              __rmDisplayLogSig = sig3;
              __rmDiagLog('display: mode=original window=' +
                vw + 'x' + vh + ' src=' +
                JSON.stringify(vp.src) + ' dpr=' +
                window.devicePixelRatio + ' logical=' +
                gw + 'x' + gh + ' backing=' + canvas.width +
                'x' + canvas.height + ' reason=' + reason);
            }
            return 'original';
          }
          var calc = __rmDisplayScaleCalc(mode, vw, vh,
                                          gw, gh);
          if (!calc) return 'no-calc';
          st.setProperty('width', calc.w + 'px',
                         'important');
          st.setProperty('height', calc.h + 'px',
                         'important');
          st.setProperty('position', 'fixed', 'important');
          st.setProperty('left', '50%', 'important');
          st.setProperty('top', '50%', 'important');
          st.setProperty('transform',
                         'translate(-50%, -50%)',
                         'important');
          st.setProperty('margin', '0', 'important');
          st.setProperty('max-width', 'none', 'important');
          st.setProperty('max-height', 'none', 'important');
          __rmPatchPageToCanvas();
          var sig = mode + ' ' + vw + 'x' + vh + ' ' +
            gw + 'x' + gh + ' ' + calc.w + 'x' + calc.h +
            ' ' + canvas.width + 'x' + canvas.height;
          if (sig !== __rmDisplayLogSig) {
            __rmDisplayLogSig = sig;
            __rmDiagLog('display: mode=' +
              __rmDisplayModeNames[mode] + ' window=' + vw +
              'x' + vh + ' src=' + JSON.stringify(vp.src) +
              ' dpr=' + window.devicePixelRatio +
              ' logical=' + gw + 'x' + gh + ' backing=' +
              canvas.width + 'x' + canvas.height + ' css=' +
              calc.w + 'x' + calc.h + ' scale=' +
              calc.scaleX.toFixed(3) + 'x' +
              calc.scaleY.toFixed(3) + ' reason=' + reason);
          }
          return 'applied ' + calc.w + 'x' + calc.h;
        } catch (e) {
          __rmDiagLog('display scale FAIL ' + e, 'warn');
          return 'FAIL ' + e;
        }
      }
      window.__rmApplyDisplayScale = __rmApplyDisplayScale;
      window.__rmSetDisplayScaleMode = function(mode) {
        __rmDisplayScaleMode = mode;
        __rmDisplayLogSig = '';
        var r = __rmApplyDisplayScale('set-mode');
        __rmDiagLog('display scale mode -> ' +
          __rmDisplayModeNames[mode] + ' (' + r + ')');
        return r;
      };
      // Keeper: the engine rewrites canvas style on
      // resize/scene changes (_updateRealScale), which
      // would silently undo our CSS box. Re-assert when
      // the displayed rect drifts from the computed one.
      setInterval(function() {
        try {
          if (__rmDisplayScaleMode === 3) return;
          var c = __rmGameCanvas();
          if (!c) return;
          var g = window.Graphics || {};
          var vp = __rmViewportSize();
          var calc = __rmDisplayScaleCalc(
            __rmDisplayScaleMode, vp.w, vp.h,
            g.width || c.width, g.height || c.height);
          if (!calc) return;
          var r = c.getBoundingClientRect();
          // Size AND centre drift: LC left the canvas
          // correctly sized for a wrong viewport but
          // parked in the top-left; size-only checks
          // never re-asserted position.
          var cx = r.left + r.width / 2;
          var cy = r.top + r.height / 2;
          if (Math.abs(r.width - calc.w) > 2 ||
              Math.abs(r.height - calc.h) > 2 ||
              Math.abs(cx - vp.w / 2) > 4 ||
              Math.abs(cy - vp.h / 2) > 4) {
            __rmApplyDisplayScale('keeper');
          }
        } catch (e) {}
      }, 1000);
      window.addEventListener('resize', function() {
        setTimeout(function() {
          __rmApplyDisplayScale('resize');
        }, 60);
      });
      window.addEventListener('orientationchange',
        function() {
          setTimeout(function() {
            __rmApplyDisplayScale('orientation');
          }, 120);
        });
      document.addEventListener('DOMContentLoaded',
        function() { __rmApplyDisplayScale('dom-ready'); });
      window.addEventListener('load', function() {
        __rmApplyDisplayScale('load');
      });
      document.addEventListener('touchmove', function(e) { e.preventDefault(); },
                                { passive: false });
      document.addEventListener('gesturestart', function(e) { e.preventDefault(); });
      document.addEventListener('contextmenu', function(e) { e.preventDefault(); });
      document.addEventListener('dblclick', function(e) { e.preventDefault(); });

      var __rmUnlockedOnce = false;
      // Foreground audio recovery state machine.
      // Device log 2026-12-30 (v1.6): on return, resume() failed
      // with InvalidStateError "Failed to start the audio device"
      // while iOS had not handed audio back yet; the context then
      // flipped to running on its own, but replayBgm had already
      // fired into the dead device and later replays never revived
      // sound. So: retry resume with backoff (native session
      // re-activated before each attempt via the rmAudio bridge),
      // replay ONLY after a successful resume with state=running
      // (+300ms settle, native session re-activated again), and if
      // any resume attempt failed along the way, force a full
      // stop+playBgm restart instead of replayBgm (the old buffer
      // source may be playing into a dead output route). Finally
      // verify _bgmBuffer.isPlaying() after 1s and force-restart
      // once if it is not actually playing.
      var __rmAudioNeedsReplay = false;
      var __rmBootAt = Date.now();
      var __rmWasHidden = false;
      var __rmRecoveryGen = 0;
      var __rmLastManualSeq = null;
      var __rmLastManualRecoveryAt = 0;
      var __rmRecoveryActive = false;
      var __rmRecoveryStartedAt = 0;
      function __rmDiagLog(msg, level) {
        if (window.__rmDiag) window.__rmDiag(msg, level);
      }
      function __rmCollectContexts() {
        var contexts = [];
        try {
          (window.__rmAudioContexts || []).forEach(function(c) {
            if (contexts.indexOf(c) < 0) contexts.push(c);
          });
          if (window.WebAudio && WebAudio._context &&
              contexts.indexOf(WebAudio._context) < 0) {
            contexts.push(WebAudio._context);
          }
        } catch (e) {}
        return contexts;
      }
      function __rmNotifyNativeActivate() {
        try {
          if (window.webkit && window.webkit.messageHandlers &&
              window.webkit.messageHandlers.rmAudio) {
            window.webkit.messageHandlers.rmAudio.postMessage('activate');
          }
        } catch (e) {}
      }
      // v1.17: JS destination route can be dead while the
      // context reports running and even a direct-to-destination
      // fallback source is inaudible (device v1.16: peak=0,
      // fallback playing, still silent, system volume=0.15).
      // Ask native to hard-reset the AVAudioSession
      // (deactivate -> ambient -> deactivate -> playback ->
      // activate), then re-measure. Still silent after that:
      // native prompts a reload (back to title, saves kept)
      // instead of silently looping recovery forever.
      var __rmHardResetTried = false;
      function __rmNotifyNativeAudio(payload) {
        try {
          if (window.webkit && window.webkit.messageHandlers &&
              window.webkit.messageHandlers.rmAudio) {
            window.webkit.messageHandlers.rmAudio
              .postMessage(payload);
            return true;
          }
        } catch (e) {}
        return false;
      }
      function __rmBgmStalled() {
        try {
          var am = window.AudioManager;
          return !!(am && am._currentBgm && am._currentBgm.name &&
            am._bgmBuffer &&
            typeof am._bgmBuffer.isPlaying === 'function' &&
            !am._bgmBuffer.isPlaying());
        } catch (e) { return false; }
      }

      // Output-layer check (2026-12-30 v1.13): recovery chain
      // completed (resume ok, force restart, verify isPlaying)
      // yet nothing audible. A plugin volume hook
      // (_savedVol_OC) may have zeroed the gain chain. Log every
      // volume value and repair zeros back to the configured
      // volume on each force restart + verify.
      function __rmVolumeChain(tag) {
        try {
          var am = window.AudioManager || {};
          var cfg = (window.ConfigManager &&
                     typeof ConfigManager.bgmVolume === 'number')
            ? ConfigManager.bgmVolume : null;
          var buf = am._bgmBuffer || {};
          var gain = (buf._gainNode && buf._gainNode.gain)
            ? buf._gainNode.gain.value : null;
          var master = (window.WebAudio && WebAudio._masterGainNode &&
                        WebAudio._masterGainNode.gain)
            ? WebAudio._masterGainNode.gain.value : null;
          __rmDiagLog('audio volume (' + tag + '): _bgmVolume=' +
            am._bgmVolume + ' config=' + cfg + ' bgm.volume=' +
            (am._currentBgm && am._currentBgm.volume) +
            ' bufferGain=' + gain + ' masterGain=' + master);
          var target = (cfg && cfg > 0) ? cfg : 90;
          var fixed = [];
          if (typeof am._bgmVolume === 'number' &&
              am._bgmVolume <= 0) {
            am._bgmVolume = target; fixed.push('_bgmVolume=' + target);
          }
          if (am._currentBgm &&
              typeof am._currentBgm.volume === 'number' &&
              am._currentBgm.volume <= 0) {
            am._currentBgm.volume = target;
            fixed.push('bgm.volume=' + target);
          }
          if (gain !== null && gain <= 0 && buf._gainNode.gain) {
            buf._gainNode.gain.value = target / 100;
            fixed.push('bufferGain=' + (target / 100));
          }
          if (master !== null && master <= 0 &&
              WebAudio._masterGainNode.gain) {
            WebAudio._masterGainNode.gain.value = 1;
            fixed.push('masterGain=1');
          }
          if (fixed.length) {
            __rmDiagLog('audio volume repaired (' + tag + '): ' +
              fixed.join(', '), 'warn');
          }
          return fixed.length;
        } catch (e) {
          __rmDiagLog('audio volume check FAIL ' + e, 'warn');
          return 0;
        }
      }
      function __rmForceRestartBgm(why) {
        try {
          var am = window.AudioManager;
          if (!am || !am._currentBgm || !am._currentBgm.name ||
              typeof am.playBgm !== 'function') {
            __rmDiagLog('audio: force restart skipped ' +
              '(no current Bgm) why=' + why, 'warn');
            return false;
          }
          __rmVolumeChain('before-restart');
          var bgm = {};
          for (var k in am._currentBgm) bgm[k] = am._currentBgm[k];
          if (typeof bgm.volume === 'number' && bgm.volume <= 0) {
            bgm.volume = 90;
          }
          __rmDiagLog('audio: force restart BGM name=' + bgm.name +
            ' why=' + why);
          window.__rmFallbackStarting = true;
          try {
            if (typeof am.stopBgm === 'function') am.stopBgm();
            am.playBgm(bgm);
          } finally {
            window.__rmFallbackStarting = false;
          }
          __rmDiagLog('audio: force restart issued name=' + bgm.name);
          // New buffer is created async; re-check its gain once
          // it exists (plugin may zero it on creation).
          setTimeout(function() {
            __rmVolumeChain('after-restart');
          }, 700);
          return true;
        } catch (e) {
          __rmDiagLog('audio: force restart FAIL ' + e, 'error');
          return false;
        }
      }
      function __rmForceRestartBgs(why) {
        try {
          var am = window.AudioManager;
          if (!am || !am._currentBgs || !am._currentBgs.name ||
              typeof am.playBgs !== 'function') return false;
          var bgs = {};
          for (var k in am._currentBgs) bgs[k] = am._currentBgs[k];
          __rmDiagLog('audio: force restart BGS name=' + bgs.name +
            ' why=' + why);
          window.__rmFallbackStarting = true;
          try {
            if (typeof am.stopBgs === 'function') am.stopBgs();
            am.playBgs(bgs);
          } finally {
            window.__rmFallbackStarting = false;
          }
          return true;
        } catch (e) {
          __rmDiagLog('audio: force restart BGS FAIL ' + e, 'error');
          return false;
        }
      }

      // v1.15: recovery chain completed, verify isPlaying=true,
      // route=Speaker, yet inaudible on device, and the volume
      // chain lines never appeared because early-return paths
      // gave native a nil ack. Now every path acks, and after a
      // force restart we MEASURE actual output: tap the master
      // gain with an AnalyserNode (tap only, not to destination,
      // so no double audio) and sample peak for ~1.2s. Peak ~0
      // while the engine claims playing = plugin gain chain /
      // routing is eating the signal; then a shell-owned player
      // decodes the current BGM itself and plays it straight to
      // destination, bypassing the plugin chain entirely.
      // Fallback player (v2.1 rewrite). v2.0 device
      // log: fallback started but fetch('.../Title_
      // music.m4a') 404'd -- fetch() to the custom
      // scheme does not go through the scheme
      // handler's extension fallback the way XHR does,
      // and only .m4a was tried while the game ships
      // .ogg. Now: XHR (same route the engine uses),
      // extensions tried in order incl. encrypted
      // variants decrypted via the engine Decrypter,
      // ogg decoded by the Vorbis WASM hook, loop +
      // volume following the game, BGS covered too,
      // and track change/stop synced via AudioManager
      // hooks below.
      var __rmFallback = { bgm: null, bgs: null };
      var __rmFallbackExts = ['ogg', 'm4a', 'mp3', 'wav',
        'rpgmvo', 'rpgmvm', 'ogg_', 'm4a_'];
      window.__rmFallbackExts = __rmFallbackExts;
      function __rmFallbackVolume(kind, track) {
        try {
          var am = window.AudioManager || {};
          var master = kind === 'bgs'
            ? am._bgsVolume : am._bgmVolume;
          var v = ((track && track.volume) || 90) / 100;
          if (typeof master === 'number') v *= master / 100;
          return Math.min(Math.max(v, 0), 1);
        } catch (e) { return 0.9; }
      }
      function __rmStopFallback(kind, why) {
        var f = __rmFallback[kind];
        if (!f) return;
        try { f.source.stop(); } catch (e) {}
        try { f.source.disconnect(); } catch (e) {}
        __rmDiagLog('audio: fallback ' + kind +
          ' stopped (' + why + ') name=' + f.name);
        __rmFallback[kind] = null;
      }
      function __rmStopFallbackBgm(why) {
        __rmStopFallback('bgm', why);
      }
      function __rmFetchArrayBuffer(url) {
        return new Promise(function(resolve, reject) {
          var xhr = new XMLHttpRequest();
          xhr.open('GET', url, true);
          xhr.responseType = 'arraybuffer';
          xhr.onload = function() {
            if (xhr.status >= 200 && xhr.status < 300 &&
                xhr.response &&
                xhr.response.byteLength > 0) {
              resolve(xhr.response);
            } else {
              reject(new Error('HTTP ' + xhr.status));
            }
          };
          xhr.onerror = function() {
            reject(new Error('XHR error'));
          };
          xhr.send();
        });
      }
      function __rmDecryptIfNeeded(ext, data) {
        var enc = ext === 'rpgmvo' || ext === 'rpgmvm' ||
          ext === 'ogg_' || ext === 'm4a_';
        if (!enc) return data;
        var d = window.Decrypter;
        if (d && typeof d.decryptArrayBuffer ===
            'function') {
          return d.decryptArrayBuffer(data);
        }
        throw new Error('encrypted ' + ext +
          ' but no Decrypter');
      }
      function __rmStartFallback(kind, track) {
        if (!track || !track.name) {
          __rmDiagLog('audio: fallback ' + kind +
            ' unavailable (no track name)', 'error');
          return Promise.resolve(false);
        }
        var ctx = null;
        try {
          var Ctor = window.AudioContext ||
            window.webkitAudioContext;
          if (Ctor) ctx = new Ctor();
        } catch (e) {
          __rmDiagLog('audio: fallback fresh context ' +
            'FAIL ' + e + ', reusing engine context',
            'warn');
        }
        if (!ctx) ctx = __rmCollectContexts()[0];
        if (!ctx) {
          __rmDiagLog('audio: fallback ' + kind +
            ' unavailable (no ctx)', 'error');
          return Promise.resolve(false);
        }
        if (ctx.state !== 'running' && ctx.resume) {
          ctx.resume();
        }
        var dir = kind === 'bgs' ? 'audio/bgs/'
                                 : 'audio/bgm/';
        var base = dir + encodeURIComponent(track.name);
        var tried = [];
        function attempt(i) {
          if (i >= __rmFallbackExts.length) {
            __rmDiagLog('audio: fallback ' + kind +
              ' FAIL all extensions tried=' +
              tried.join(',') + ' name=' + track.name,
              'error');
            return Promise.resolve(false);
          }
          var ext = __rmFallbackExts[i];
          tried.push(ext);
          return __rmFetchArrayBuffer(base + '.' + ext)
            .then(function(data) {
              return ctx.decodeAudioData(
                __rmDecryptIfNeeded(ext, data));
            })
            .then(function(buffer) {
              __rmStopFallback(kind, 'restart');
              var src = ctx.createBufferSource();
              src.buffer = buffer;
              src.loop = true;
              var gain = ctx.createGain();
              gain.gain.value =
                __rmFallbackVolume(kind, track);
              src.connect(gain);
              gain.connect(ctx.destination);
              src.start(0);
              __rmFallback[kind] = {
                source: src, gain: gain, ctx: ctx,
                name: track.name, ext: ext,
                volume: track.volume };
              __rmDiagLog('audio: fallback ' + kind +
                ' playing name=' + track.name +
                ' ext=' + ext + ' loop=true gain=' +
                gain.gain.value.toFixed(2) +
                ' tried=' + tried.join(',') +
                ' state=' + ctx.state);
              // No audio-ok here: scheduling a buffer is
              // not evidence of audible output (v2.2 log
              // contradiction). audio-ok is sent only
              // after the peak check below verifies it.
              return true;
            })
            .catch(function(e) {
              // 404s are expected while probing
              // extensions: one aggregated line at the
              // end, not one error per miss.
              return attempt(i + 1);
            });
        }
        return attempt(0);
      }
      window.__rmStartFallbackBgm = function(bgm) {
        return __rmStartFallback('bgm', bgm)
          .then(function(ok) {
            // BGS rides along: same dead destination
            // route silences it too.
            try {
              var am = window.AudioManager;
              if (ok && am && am._currentBgs &&
                  am._currentBgs.name &&
                  !__rmFallback.bgs) {
                __rmStartFallback('bgs', am._currentBgs);
              }
            } catch (e) {}
            return ok;
          });
      };
      window.__rmFallbackState = function() {
        return {
          bgm: __rmFallback.bgm
            ? __rmFallback.bgm.name : null,
          bgs: __rmFallback.bgs
            ? __rmFallback.bgs.name : null };
      };
      // Native audio takeover (v2.3): device v2.2 proved
      // the whole WebAudio output route in WebContent can
      // be dead (engine + fresh JS fallback both peak=0
      // after hard reset). Native AVAudioEngine playback
      // in the shell process is the remaining route short
      // of a page reload. JS owns detection and track
      // sync; native owns decode + rendering.
      var __rmNativeActive = false;
      var __rmNativePending = false;
      // Foreground-trigger timestamp for the recovery
      // elapsed log (v2.4): set when a recovery/fast-path
      // starts, reported when sound is confirmed.
      var __rmRecoveryT0 = 0;
      function __rmRecoveryElapsedMs() {
        return __rmRecoveryT0
          ? (Date.now() - __rmRecoveryT0) : -1;
      }
      function __rmEncryptionKey() {
        try {
          if (window.Decrypter &&
              Decrypter._encryptionKey) {
            return Decrypter._encryptionKey;
          }
          if (window.$dataSystem &&
              $dataSystem.encryptionKey) {
            return $dataSystem.encryptionKey;
          }
        } catch (e) {}
        return null;
      }
      function __rmTrackPayload(kind, track) {
        if (!track || !track.name) return null;
        return {
          kind: kind, name: track.name,
          volume: __rmFallbackVolume(kind, track),
          pan: track.pan || 0,
          pitch: track.pitch || 100 };
      }
      function __rmStartNativeAudio(why) {
        if (!__rmNativeAudioEnabled) {
          __rmDiagLog('audio: native fallback disabled ' +
            'in settings, not starting (' + why + ')',
            'warn');
          return false;
        }
        if (__rmNativeActive || __rmNativePending) {
          __rmDiagLog('audio: native fallback already ' +
            (__rmNativeActive ? 'active' : 'pending') +
            ' (' + why + ')');
          return true;
        }
        var am = window.AudioManager || {};
        var bgm = __rmTrackPayload('bgm', am._currentBgm);
        var bgs = __rmTrackPayload('bgs', am._currentBgs);
        if (!bgm && !bgs) {
          __rmDiagLog('audio: native fallback unavailable ' +
            '(no current BGM/BGS) why=' + why, 'error');
          return false;
        }
        __rmStopFallback('bgm', 'native takeover');
        __rmStopFallback('bgs', 'native takeover');
        __rmNativePending = true;
        var sent = __rmNotifyNativeAudio({
          type: 'native-fallback-start', why: why,
          bgm: bgm, bgs: bgs,
          encryptionKey: __rmEncryptionKey() });
        __rmDiagLog('audio: native fallback requested (' +
          why + ') bgm=' + (bgm && bgm.name) + ' bgs=' +
          (bgs && bgs.name) + ' bridge=' +
          (sent ? 'sent' : 'UNAVAILABLE'));
        if (!sent) __rmNativePending = false;
        return sent;
      }
      window.__rmStartNativeAudio = __rmStartNativeAudio;
      // v2.4 fast path: this game already proved (peak=0
      // + hard reset ineffective + native takeover
      // playing, remembered natively per game) that the
      // WebAudio route dies on backgrounding. Skip the
      // resume/sample/hard-reset chain and hand BGM/BGS
      // straight to the native player. Engine tracks are
      // stopped first so a revived route cannot double
      // with native; _current* are restored so track-sync
      // hooks and the peak watch keep working (engine
      // audible again still stops native). No current
      // track -> fall back to the normal chain.
      window.__rmFastNativeResume = function(reason, seq) {
        __rmRecoveryT0 = Date.now();
        __rmDiagLog('audio fast-native enter' +
          (seq ? ' #' + seq : '') + ' reason=' + reason +
          ' nativeActive=' + __rmNativeActive +
          ' pending=' + __rmNativePending);
        if (__rmNativeActive) {
          __rmNotifyNativeAudio({
            type: 'native-resume', why: reason });
          __rmAudioNeedsReplay = false;
          __rmDiagLog('audio: native already active; ' +
            'resumed directly recoveryElapsedMs=' +
            __rmRecoveryElapsedMs());
          return 'ack' + (seq ? ' #' + seq : '') + ' ' +
            reason + ' fast-native-resume';
        }
        if (__rmNativePending) {
          return 'ack' + (seq ? ' #' + seq : '') + ' ' +
            reason + ' fast-native-pending';
        }
        var am = window.AudioManager || {};
        var hasTrack = (am._currentBgm &&
            am._currentBgm.name) ||
          (am._currentBgs && am._currentBgs.name);
        if (!hasTrack || !__rmNativeAudioEnabled) {
          __rmDiagLog('audio: fast-native unavailable ' +
            '(track=' + !!hasTrack + ' enabled=' +
            __rmNativeAudioEnabled +
            '); normal recovery chain', 'warn');
          return resumeAudio(reason, seq);
        }
        var bgmCopy = null, bgsCopy = null;
        if (am._currentBgm) {
          bgmCopy = {};
          for (var k in am._currentBgm) {
            bgmCopy[k] = am._currentBgm[k];
          }
        }
        if (am._currentBgs) {
          bgsCopy = {};
          for (var k2 in am._currentBgs) {
            bgsCopy[k2] = am._currentBgs[k2];
          }
        }
        window.__rmFallbackStarting = true;
        try {
          if (typeof am.stopBgm === 'function') {
            am.stopBgm();
          }
          if (typeof am.stopBgs === 'function') {
            am.stopBgs();
          }
        } catch (e) {} finally {
          window.__rmFallbackStarting = false;
        }
        if (bgmCopy) am._currentBgm = bgmCopy;
        if (bgsCopy) am._currentBgs = bgsCopy;
        __rmAudioNeedsReplay = false;
        if (__rmStartNativeAudio('remembered-fast-path')) {
          // Resume contexts in parallel for SE/engine
          // state; BGM/BGS stay stopped engine-side, and
          // SE rides native while it is active.
          __rmCollectContexts().forEach(function(ctx) {
            if (ctx.state !== 'running' && ctx.resume) {
              try {
                var pr = ctx.resume();
                if (pr && pr.catch) pr.catch(function() {});
              } catch (e) {}
            }
          });
          return 'ack' + (seq ? ' #' + seq : '') + ' ' +
            reason + ' fast-native-start';
        }
        __rmDiagLog('audio: fast-native start failed; ' +
          'normal recovery chain', 'error');
        return resumeAudio(reason, seq);
      };
      // Native reports takeover result here. Only a
      // confirmed native start counts as output; the old
      // JS fallback sent audio-ok the moment it scheduled
      // a buffer, before any peak check, which produced
      // the contradictory log pair "confirmed output
      // via=fallback-bgm" followed by the silent prompt
      // (device v2.2).
      window.__rmSetNativeAudioActive = function(on, detail) {
        __rmNativePending = false;
        __rmNativeActive = !!on;
        __rmDiagLog('audio: native fallback ' +
          (on ? 'ACTIVE' : 'inactive') + ' ' +
          (detail || '') +
          (on && __rmRecoveryT0
            ? ' recoveryElapsedMs=' +
              __rmRecoveryElapsedMs()
            : ''));
        if (!on) {
          __rmDiagLog('audio: native fallback failed; ' +
            'JS fallback / reload prompt remain', 'error');
        }
      };
      window.__rmSetNativeAudioEnabled = function(on) {
        __rmNativeAudioEnabled = !!on;
        __rmDiagLog('audio: native fallback setting -> ' +
          (on ? 'auto' : 'off'));
        if (!on && (__rmNativeActive || __rmNativePending)) {
          __rmNativeActive = false;
          __rmNativePending = false;
          __rmNotifyNativeAudio({
            type: 'native-stop', why: 'setting off' });
        }
      };
      window.__rmNativeAudioState = function() {
        return { active: __rmNativeActive,
                 pending: __rmNativePending,
                 enabled: __rmNativeAudioEnabled };
      };
      // While native owns BGM/BGS, periodically re-measure
      // the engine master peak: two consecutive audible
      // readings mean the WebAudio route revived (e.g.
      // after a later background cycle) and native must
      // stop to avoid double audio. One reading can be an
      // SE transient, hence two.
      var __rmNativeAudibleStreak = 0;
      setInterval(function() {
        if (!__rmNativeActive) {
          __rmNativeAudibleStreak = 0;
          return;
        }
        __rmSampleOutputPeak(function(peak) {
          if (!__rmNativeActive) return;
          if (peak !== null && peak >= 0.001) {
            __rmNativeAudibleStreak++;
            __rmDiagLog('audio: engine peak=' +
              peak.toFixed(4) + ' while native active (' +
              __rmNativeAudibleStreak + '/2)');
            if (__rmNativeAudibleStreak >= 2) {
              __rmNativeAudibleStreak = 0;
              __rmNativeActive = false;
              __rmNotifyNativeAudio({
                type: 'native-stop',
                why: 'engine audible again' });
              __rmDiagLog('audio: engine audible again; ' +
                'native fallback stopped');
            }
          } else {
            __rmNativeAudibleStreak = 0;
          }
        }, null, 'native-watch');
      }, 15000);
      // Keep fallback gain following game volume
      // changes (options menu) while it is in charge.
      var __rmNativeVolumes = {};
      setInterval(function() {
        try {
          var am = window.AudioManager || {};
          ['bgm', 'bgs'].forEach(function(kind) {
            var cur = kind === 'bgs' ? am._currentBgs
                                     : am._currentBgm;
            var f = __rmFallback[kind];
            if (f) {
              f.gain.gain.value = __rmFallbackVolume(
                kind, cur || f);
            }
            if (__rmNativeActive && cur && cur.name) {
              var v = __rmFallbackVolume(kind, cur);
              if (__rmNativeVolumes[kind] === undefined ||
                  Math.abs(__rmNativeVolumes[kind] - v) >
                    0.01) {
                __rmNativeVolumes[kind] = v;
                __rmNotifyNativeAudio({
                  type: 'native-volume', kind: kind,
                  volume: v });
              }
            }
          });
        } catch (e) {}
      }, 1000);
      function __rmSampleOutputPeak(done, tapNode, label) {
        var master = tapNode || (window.WebAudio &&
          WebAudio._masterGainNode);
        // v1.26: the analyser MUST live in the tap node's
        // own context. Device log 2026-12-31 (MZ, two
        // contexts): ctx was contexts[0] while the master
        // gain belonged to the other context, so every
        // tap threw "Source and destination nodes belong
        // to different audio contexts", peak was never
        // measured, and hard-reset/fallback never fired.
        var ctx = (master && master.context) ||
          __rmCollectContexts()[0];
        if (!ctx || !master || !ctx.createAnalyser) {
          __rmDiagLog('audio: output peak unavailable ' +
            '(no ctx/master/analyser)', 'warn');
          done(null);
          return;
        }
        var analyser;
        var tapSink = null;
        try {
          analyser = ctx.createAnalyser();
          analyser.fftSize = 2048;
          master.connect(analyser);
          // Pull the tap branch through a zero-gain node
          // into destination. A branch ending at an
          // analyser is not guaranteed to be rendered by
          // every WebAudio implementation (rendering is
          // pulled from destination), which would report
          // peak=0 even for audible output and falsely
          // escalate. Zero gain keeps it inaudible.
          tapSink = ctx.createGain();
          tapSink.gain.value = 0;
          analyser.connect(tapSink);
          tapSink.connect(ctx.destination);
        } catch (e) {
          __rmDiagLog('audio: analyser tap FAIL ' + e, 'warn');
          done(null);
          return;
        }
        var buf = new Float32Array(analyser.fftSize);
        var peak = 0, samples = 0;
        var finished = false;
        function finish() {
          if (finished) return;
          finished = true;
          clearInterval(iv);
          try { master.disconnect(analyser); } catch (e) {}
          try { analyser.disconnect(); } catch (e) {}
          try { if (tapSink) tapSink.disconnect(); }
          catch (e) {}
          __rmDiagLog('audio: output peak=' +
            peak.toFixed(4) + ' over ' +
            (samples / 10).toFixed(1) + 's' +
            (label ? ' (' + label + ')' : ''));
          done(peak);
        }
        // v2.4: 0.6s window (was 1.2s) and an early exit
        // once audible signal is proven (>=0.001 over at
        // least 0.3s), so a healthy game confirms fast and
        // the silent verdict arrives sooner. A silent
        // verdict still needs the whole window; BGM with a
        // >0.6s silent gap could false-trigger, but that
        // only costs one hard reset + re-verify, and the
        // second sample must also be silent before native
        // takeover -- no double audio either way.
        var iv = setInterval(function() {
          try {
            if (analyser.getFloatTimeDomainData) {
              analyser.getFloatTimeDomainData(buf);
            } else {
              var bytes = new Uint8Array(analyser.fftSize);
              analyser.getByteTimeDomainData(bytes);
              for (var i = 0; i < bytes.length; i++) {
                buf[i] = (bytes[i] - 128) / 128;
              }
            }
            for (var j = 0; j < buf.length; j++) {
              var a = Math.abs(buf[j]);
              if (a > peak) peak = a;
            }
          } catch (e) {}
          samples++;
          if ((samples >= 3 && peak >= 0.001) ||
              samples >= 6) {
            finish();
          }
        }, 100);
      }
      window.__rmSampleOutputPeak = __rmSampleOutputPeak;
      function __rmVerifyBgm(gen, alreadyForced, stage) {
        var delay = (typeof window.__rmVerifyDelayMs === 'number')
          ? window.__rmVerifyDelayMs : 400;
        setTimeout(function() {
          if (gen !== __rmRecoveryGen) return;
          try {
            var am = window.AudioManager;
            if (!am || !am._currentBgm || !am._currentBgm.name) {
              __rmDiagLog('audio: verify skipped (no current Bgm)');
              __rmRecoveryActive = false;
              return;
            }
            var playing = null;
            if (am._bgmBuffer &&
                typeof am._bgmBuffer.isPlaying === 'function') {
              playing = !!am._bgmBuffer.isPlaying();
            }
            __rmDiagLog('audio: verify BGM name=' +
              am._currentBgm.name + ' isPlaying=' + playing);
            __rmVolumeChain('verify');
            if (playing === true &&
                !(window.WebAudio &&
                  WebAudio._masterGainNode)) {
              // No master gain to tap (engine not fully
              // up): output unverified, do not escalate
              // into hard-reset/fallback on no evidence.
              __rmDiagLog('audio: verify output unverified ' +
                '(no master gain node)', 'warn');
              __rmRecoveryActive = false;
              return;
            }
            if (playing === true) {
              var bgmCopy = {};
              for (var k2 in am._currentBgm) {
                bgmCopy[k2] = am._currentBgm[k2];
              }
              __rmSampleOutputPeak(function(peak) {
                if (peak !== null && peak >= 0.001) {
                  __rmHardResetTried = false;
                  if (__rmFallback.bgm || __rmFallback.bgs) {
                    __rmStopFallback('bgm',
                      'engine audible again');
                    __rmStopFallback('bgs',
                      'engine audible again');
                  }
                  if (__rmNativeActive) {
                    __rmNativeActive = false;
                    __rmNotifyNativeAudio({
                      type: 'native-stop',
                      why: 'engine audible again' });
                  }
                  __rmDiagLog('audio: output signal present ' +
                    'at master gain (peak=' +
                    peak.toFixed(4) +
                    ' recoveryElapsedMs=' +
                    __rmRecoveryElapsedMs() +
                    ', pre-destination; ' +
                    'if still inaudible press 恢复声音 again ' +
                    'to escalate)');
                  __rmNotifyNativeAudio({ type: 'audio-ok',
                    via: 'master-gain-peak' });
                  return;
                }
                if (peak === null) {
                  // Tap failed: output is UNVERIFIED, not
                  // proven silent. Still escalate through
                  // hard-reset/fallback instead of giving
                  // up silently (v1.25 dead end).
                  __rmDiagLog('audio: output peak ' +
                    'unverified (analyser tap failed); ' +
                    'escalating as if silent', 'warn');
                  peak = 0;
                }
                // peak ~0 while engine claims playing.
                if (!__rmHardResetTried && stage !== 'fallback') {
                  __rmHardResetTried = true;
                  __rmDiagLog('audio: engine playing but ' +
                    'output silent (peak=' + peak.toFixed(4) +
                    '); JS destination route suspected dead, ' +
                    'requesting native session hard reset ' +
                    '(check system volume too)', 'error');
                  __rmStopFallbackBgm('hard-reset');
                  var sent = __rmNotifyNativeAudio({
                    type: 'hard-reset', bgm: bgmCopy.name });
                  __rmDiagLog('audio: hard-reset bridge ' +
                    (sent ? 'sent' : 'UNAVAILABLE'), 'warn');
                  setTimeout(function() {
                    __rmForceRestartBgm('after-hard-reset');
                    __rmVerifyBgm(gen, true, 'after-hard-reset');
                  }, 400);
                  return;
                }
                if (stage !== 'fallback' && !__rmFallback.bgm &&
                    !__rmNativeActive && !__rmNativePending &&
                    __rmNativeAudioEnabled) {
                  __rmDiagLog('audio: still silent after ' +
                    'hard reset; starting native audio ' +
                    'fallback (WebAudio route presumed ' +
                    'dead)', 'error');
                  try {
                    if (typeof am.stopBgm === 'function') {
                      am.stopBgm();
                    }
                  } catch (e) {}
                  am._currentBgm = bgmCopy;
                  if (__rmStartNativeAudio(
                        'peak-zero-after-hard-reset')) {
                    return;
                  }
                  // Native bridge unavailable: fall
                  // through to the JS fallback below.
                }
                if (stage !== 'fallback' && !__rmFallback.bgm) {
                  __rmDiagLog('audio: still silent after ' +
                    'hard reset; starting fallback player',
                    'error');
                  try {
                    if (typeof am.stopBgm === 'function') {
                      am.stopBgm();
                    }
                  } catch (e) {}
                  // stopBgm may clear _currentBgm; restore so
                  // the engine still knows the current track.
                  am._currentBgm = bgmCopy;
                  window.__rmStartFallbackBgm(bgmCopy)
                    .then(function(ok) {
                      if (!ok || !__rmFallback.bgm) return;
                      __rmSampleOutputPeak(function(fpeak) {
                        if (fpeak === null || fpeak < 0.001) {
                          __rmDiagLog('audio: fallback also ' +
                            'silent/unverified (peak=' +
                            fpeak + '); destination ' +
                            'route dead, prompting reload',
                            'error');
                          __rmNotifyNativeAudio({
                            type: 'silent-reload-prompt',
                            bgm: bgmCopy.name });
                        } else if (fpeak !== null) {
                          __rmDiagLog('audio: fallback output ' +
                            'audible (peak=' +
                            fpeak.toFixed(4) + '); if still ' +
                            'inaudible check system volume');
                          __rmNotifyNativeAudio({
                            type: 'audio-ok',
                            via: 'fallback-peak-verified' });
                        }
                      }, __rmFallback.bgm.gain, 'fallback');
                    });
                  return;
                }
                if (stage === 'fallback') {
                  __rmNotifyNativeAudio({
                    type: 'silent-reload-prompt',
                    bgm: bgmCopy.name });
                }
              });
            }
            if (playing === false && !alreadyForced) {
              if (__rmForceRestartBgm('verify-not-playing')) {
                __rmVerifyBgm(gen, true);
                return;
              }
            }
            if (playing === false && alreadyForced) {
              __rmDiagLog('audio: BGM still not playing after ' +
                'force restart', 'error');
            }
          } catch (e) {
            __rmDiagLog('audio: verify FAIL ' + e, 'error');
          }
          __rmRecoveryActive = false;
        }, delay);
      }

      // Fallback sync (v2.1): while the fallback
      // player is in charge, engine track changes and
      // stops must move the fallback too -- otherwise
      // the old track loops over the new scene, or
      // keeps playing after the game stops BGM. Same
      // name (recovery force-restart) is ignored.
      var __rmPlayBgmHooked = false;
      setInterval(function() {
        try {
          var am = window.AudioManager;
          if (!am) return;
          [['playBgm', 'bgm'], ['playBgs', 'bgs']]
            .forEach(function(pair) {
              var fn = pair[0], kind = pair[1];
              if (typeof am[fn] === 'function' &&
                  !am[fn].__rmFallbackWrapped) {
                var orig = am[fn];
                var wrapped = function(track, pos) {
                  if (__rmNativeActive &&
                      !window.__rmFallbackStarting) {
                    if (track && track.name) {
                      __rmNotifyNativeAudio({
                        type: 'native-track',
                        track: __rmTrackPayload(kind, track),
                        encryptionKey:
                          __rmEncryptionKey() });
                    } else {
                      __rmNotifyNativeAudio({
                        type: 'native-stop-track',
                        kind: kind,
                        why: 'engine ' + fn + ' empty' });
                    }
                  }
                  var f = __rmFallback[kind];
                  if (f && track && track.name &&
                      track.name !== f.name) {
                    __rmDiagLog('audio: fallback ' + kind +
                      ' sync track change ' + f.name +
                      ' -> ' + track.name);
                    __rmStartFallback(kind, track);
                  } else if (f && (!track ||
                      !track.name)) {
                    __rmStopFallback(kind,
                      'engine ' + fn + ' empty');
                  }
                  return orig.apply(this, arguments);
                };
                wrapped.__rmWrapped = true;
                wrapped.__rmFallbackWrapped = true;
                if (orig.__rmEmptyNameGuarded) {
                  wrapped.__rmEmptyNameGuarded = true;
                }
                am[fn] = wrapped;
                if (!__rmPlayBgmHooked) {
                  __rmPlayBgmHooked = true;
                  __rmDiagLog('audio: hooked ' +
                    'AudioManager.playBgm/playBgs/stop* ' +
                    '(fallback sync)');
                }
              }
            });
          [['stopBgm', 'bgm'], ['stopBgs', 'bgs']]
            .forEach(function(pair) {
              var fn = pair[0], kind = pair[1];
              if (typeof am[fn] === 'function' &&
                  !am[fn].__rmFallbackWrapped) {
                var origStop = am[fn];
                var wrappedStop = function() {
                  // Recovery stops the engine right
                  // before starting the fallback; that
                  // stop must not kill a fallback that
                  // is not running yet (it is null then)
                  // and same-track restarts re-enter via
                  // playBgm. A stop while fallback plays
                  // is a real game stop: sync it.
                  if (__rmNativeActive &&
                      !window.__rmFallbackStarting) {
                    __rmNotifyNativeAudio({
                      type: 'native-stop-track',
                      kind: kind, why: 'engine ' + fn });
                  }
                  if (__rmFallback[kind] &&
                      !window.__rmFallbackStarting) {
                    __rmStopFallback(kind,
                      'engine ' + fn);
                  }
                  return origStop.apply(this, arguments);
                };
                wrappedStop.__rmWrapped = true;
                wrappedStop.__rmFallbackWrapped = true;
                am[fn] = wrappedStop;
              }
            });
          // SE/ME one-shots ride the native player while
          // it owns BGM/BGS: the dead WebAudio route
          // silences them too. Engine still plays its own
          // (silent) copy; if the route revives, the
          // periodic peak watch stops native takeover.
          [['playSe', 'se'], ['playMe', 'me']]
            .forEach(function(pair) {
              var fn = pair[0], kind = pair[1];
              if (typeof am[fn] === 'function' &&
                  !am[fn].__rmNativeWrapped) {
                var origSe = am[fn];
                var wrappedSe = function(track) {
                  if (__rmNativeActive && track &&
                      track.name) {
                    var master = kind === 'me'
                      ? am._meVolume : am._seVolume;
                    var v = ((track.volume || 90) / 100) *
                      (typeof master === 'number'
                        ? master / 100 : 1);
                    __rmNotifyNativeAudio({
                      type: 'native-se', kind: kind,
                      name: track.name,
                      volume: Math.min(Math.max(v, 0), 1),
                      pitch: track.pitch || 100,
                      encryptionKey: __rmEncryptionKey() });
                  }
                  return origSe.apply(this, arguments);
                };
                wrappedSe.__rmWrapped = true;
                wrappedSe.__rmNativeWrapped = true;
                if (origSe.__rmEmptyNameGuarded) {
                  wrappedSe.__rmEmptyNameGuarded = true;
                }
                am[fn] = wrappedSe;
              }
            });
        } catch (e) {}
      }, 1000);
      function __rmScheduleReplay(gen, hadResumeFailure) {
        __rmNotifyNativeActivate();
        var delay = (typeof window.__rmReplayDelayMs === 'number')
          ? window.__rmReplayDelayMs : 300;
        __rmDiagLog('audio: resume ok, replay in ' + delay + 'ms' +
          ' (force restart' +
          (hadResumeFailure ? ': earlier resume failed' : '') + ')');
        setTimeout(function() {
          if (gen !== __rmRecoveryGen) return;
          // Never call replayBgm/replayBgs: a plugin hook on them
          // throws (undefined _savedVol_OC, device log 2026-12-30)
          // and the old buffer may target a dead output route.
          // Always stop+play the current tracks instead.
          var didBgm = __rmForceRestartBgm(
            hadResumeFailure ? 'resume-had-failed' : 'recovery');
          var didBgs = __rmForceRestartBgs('recovery');
          if (!didBgm && !didBgs) {
            __rmDiagLog('unlock: replay skipped ' +
              '(no current Bgm/Bgs in engine)');
            __rmRecoveryActive = false;
            return;
          }
          __rmAudioNeedsReplay = false;
          __rmVerifyBgm(gen, false);
        }, delay);
      }
      function __rmAttemptResume(gen, attempt, hadFailure) {
        if (gen !== __rmRecoveryGen) return;
        if (document.visibilityState === 'hidden') {
          __rmDiagLog('audio: recovery paused (page hidden) ' +
            'attempt=' + attempt);
          __rmAudioNeedsReplay = true;
          __rmRecoveryActive = false;
          return;
        }
        var contexts = __rmCollectContexts();
        var closed = contexts.filter(function(c) {
          return c.state === 'closed';
        });
        if (closed.length) {
          __rmDiagLog('audio: ctx CLOSED, cannot revive; ' +
            'use menu reload', 'error');
          __rmRecoveryActive = false;
          return;
        }
        contexts.forEach(function(ctx) {
          if (ctx.sampleRate && (ctx.sampleRate < 8000 ||
              ctx.sampleRate > 192000)) {
            __rmDiagLog('audio: ctx sampleRate abnormal=' +
              ctx.sampleRate, 'warn');
          }
          if (!__rmUnlockedOnce && ctx.createBuffer &&
              ctx.createBufferSource) {
            try {
              var src = ctx.createBufferSource();
              src.buffer = ctx.createBuffer(1, 1, ctx.sampleRate || 44100);
              src.connect(ctx.destination);
              src.start(0);
            } catch (e) {}
          }
        });
        if (contexts.length) __rmUnlockedOnce = true;
        var stuck = contexts.filter(function(c) {
          return c.state !== 'running';
        });
        if (!stuck.length) {
          __rmDiagLog('audio: resume attempt ' + attempt +
            ' ok (already running)');
          __rmScheduleReplay(gen, hadFailure);
          return;
        }
        // Native session first, then JS resume: device hand-back
        // needs both, in this order, on every attempt.
        __rmNotifyNativeActivate();
        __rmDiagLog('audio: resume attempt ' + attempt +
          ' states=' + stuck.map(function(c) {
            return c.state + '@' + (c.sampleRate || '?');
          }).join(','));
        var pending = stuck.length;
        var failed = null;
        function done(err) {
          if (err && !failed) failed = err;
          if (--pending > 0) return;
          if (gen !== __rmRecoveryGen) return;
          var stillStuck = __rmCollectContexts().filter(function(c) {
            return c.state !== 'running' && c.state !== 'closed';
          });
          if (!failed && !stillStuck.length) {
            __rmDiagLog('audio: resume attempt ' + attempt +
              ' ok, state=running');
            __rmScheduleReplay(gen, hadFailure);
            return;
          }
          __rmDiagLog('audio: resume attempt ' + attempt + ' FAIL ' +
            (failed || ('still ' + stillStuck.map(function(c) {
              return c.state;
            }).join(','))), 'error');
          var delays = (window.__rmAudioRetryDelays &&
              window.__rmAudioRetryDelays.length)
            ? window.__rmAudioRetryDelays : [300, 800, 1500, 1500];
          if (attempt > delays.length) {
            __rmDiagLog('audio: resume retries exhausted after ' +
              attempt + ' attempts; use menu 恢复声音/重载游戏',
              'error');
            __rmAudioNeedsReplay = true;
            __rmRecoveryActive = false;
            return;
          }
          var wait = delays[attempt - 1];
          __rmDiagLog('audio: resume retry ' + (attempt + 1) +
            ' in ' + wait + 'ms');
          setTimeout(function() {
            __rmAttemptResume(gen, attempt + 1, true);
          }, wait);
        }
        // Device log 2026-12-30 (v1.9): after a LONG background
        // stay (~40s) resume() returned a promise that never
        // settled -- no resolve, no reject -- so the recovery
        // stayed "in flight" forever, dedupe swallowed every
        // later signal, and the context sat in interrupted while
        // SE/BGM decoded into silence. Short stays recovered
        // fine. So every resume races a timeout; a timeout is a
        // failure and retries with backoff (native session
        // re-activated before each attempt, above). From the 3rd
        // attempt, first suspend() then resume(): cycling the
        // context through suspended unsticks an interrupted
        // context whose resume alone hangs. suspend() can hang
        // too, so it races its own shorter timeout and we resume
        // regardless of its outcome.
        var resumeTimeout = (typeof window.__rmResumeTimeoutMs ===
          'number') ? window.__rmResumeTimeoutMs : 1500;
        stuck.forEach(function(ctx) {
          var settled = false;
          function settle(err) {
            if (settled) return;
            settled = true;
            done(err);
          }
          function doResume() {
            var timer = setTimeout(function() {
              __rmDiagLog('audio: resume attempt ' + attempt +
                ' timeout after ' + resumeTimeout + 'ms state=' +
                ctx.state, 'error');
              settle(new Error('resume timeout after ' +
                resumeTimeout + 'ms'));
            }, resumeTimeout);
            try {
              var p = ctx.resume();
              if (p && p.then) {
                p.then(function() {
                         clearTimeout(timer); settle(null); },
                       function(e) {
                         clearTimeout(timer); settle(e); });
              } else {
                clearTimeout(timer);
                settle(null);
              }
            } catch (e) { clearTimeout(timer); settle(e); }
          }
          if (attempt >= 3 && typeof ctx.suspend === 'function' &&
              ctx.state !== 'suspended' && ctx.state !== 'closed') {
            __rmDiagLog('audio: suspend-resume attempt ' + attempt +
              ' state=' + ctx.state);
            var suspendDone = false;
            var suspendTimer = setTimeout(function() {
              if (suspendDone) return;
              suspendDone = true;
              __rmDiagLog('audio: suspend timeout attempt ' +
                attempt + ' state=' + ctx.state +
                ', resuming anyway', 'warn');
              doResume();
            }, Math.min(800, resumeTimeout));
            function afterSuspend(err) {
              if (suspendDone) return;
              suspendDone = true;
              clearTimeout(suspendTimer);
              __rmDiagLog('audio: suspend ' +
                (err ? 'FAIL ' + err : 'ok') + ' attempt ' +
                attempt + ' state=' + ctx.state +
                ', now resume', err ? 'warn' : 'info');
              doResume();
            }
            try {
              var sp = ctx.suspend();
              if (sp && sp.then) {
                sp.then(function() { afterSuspend(null); },
                        function(e) { afterSuspend(e); });
              } else {
                afterSuspend(null);
              }
            } catch (e) { afterSuspend(e); }
          } else {
            doResume();
          }
        });
      }
      function resumeAudio(reason, seq) {
        // First line, unconditional: device log 2026-12-30 (v1.10)
        // showed native triggers with NO JS resume lines at all
        // after a long background stay, so entry itself must be
        // visible before startup-grace/dedupe can skip anything.
        __rmDiagLog('audio resume enter' +
          (seq ? ' #' + seq : '') + ' reason=' + reason +
          ' states=' + __rmCollectContexts().map(function(c) {
            return c.state + '@' + (c.sampleRate || '?');
          }).join(',') + ' active=' + __rmRecoveryActive +
          ' ageMs=' + (__rmRecoveryActive
            ? (Date.now() - __rmRecoveryStartedAt) : 0) +
          ' needsReplay=' + __rmAudioNeedsReplay);
        var manual = String(reason).indexOf('manual') === 0;
        if (__rmNativeActive && !manual) {
          __rmDiagLog('audio: native fallback active; ' +
            'foreground signal only resumes native (' +
            reason + ')');
          __rmNotifyNativeAudio({
            type: 'native-resume', why: reason });
          __rmAudioNeedsReplay = false;
          return 'ack' + (seq ? ' #' + seq : '') + ' ' +
            reason + ' native-active';
        }
        if (manual && seq &&
            seq === __rmLastManualSeq) {
          // Native sends nudge 1 + nudge 2 with the
          // SAME sequence ~1s apart. v2.0 counted both
          // as manual presses, so the escalation timer
          // kept resetting and the user's real second
          // press never prompted (device log: manual
          // #12 twice, 1s apart, same chain).
          __rmDiagLog('audio: manual nudge duplicate ' +
            'seq=' + seq + ' ignored');
          return 'ack #' + seq + ' ' + reason +
            ' skipped-duplicate-nudge';
        }
        if (manual) {
          __rmLastManualSeq = seq || null;
          __rmHardResetTried = false;
          // v1.26 escalation: the analyser tap measures
          // signal BEFORE the destination, so peak>0
          // cannot prove audibility. The user's ears are
          // the ground truth: a second manual 恢复声音
          // within 90s means the first recovery (resume +
          // force restart, maybe fallback) still produced
          // no audible sound, i.e. the destination route
          // is dead. Go straight to the native reload
          // prompt instead of repeating a chain that
          // already "succeeded" silently.
          var nowMs = Date.now();
          var sinceManual = nowMs - __rmLastManualRecoveryAt;
          __rmLastManualRecoveryAt = nowMs;
          if (sinceManual < 90000 && sinceManual > 0) {
            var amNow = window.AudioManager;
            var bgmName = (amNow && amNow._currentBgm &&
              amNow._currentBgm.name) || '?';
            // v2.3: before prompting a reload, try the
            // native player -- the user's second press is
            // proof the JS route is inaudible, which is
            // exactly the native takeover condition. Only
            // if native is already active (and still
            // inaudible to the user) or disabled does the
            // reload prompt remain.
            if (__rmNativeAudioEnabled &&
                !__rmNativeActive && !__rmNativePending) {
              __rmDiagLog('audio: manual recovery again ' +
                'within ' +
                Math.round(sinceManual / 1000) +
                's; starting native audio fallback ' +
                'instead of reload prompt', 'error');
              if (__rmStartNativeAudio('manual-second')) {
                return 'ack' + (seq ? ' #' + seq : '') +
                  ' ' + reason + ' escalated-native';
              }
            }
            __rmDiagLog('audio: manual recovery again ' +
              'within ' + Math.round(sinceManual / 1000) +
              's; previous recovery inaudible, ' +
              'destination route presumed dead, ' +
              'prompting reload', 'error');
            __rmNotifyNativeAudio({
              type: 'silent-reload-prompt', bgm: bgmName });
            return 'ack' + (seq ? ' #' + seq : '') + ' ' +
              reason + ' escalated-reload-prompt';
          }
        }
        if (manual && __rmRecoveryActive) {
          // Manual recovery forcibly resets a possibly wedged
          // state machine instead of queueing behind it.
          __rmDiagLog('audio: manual recovery resetting state ' +
            'machine (was active ' +
            (Date.now() - __rmRecoveryStartedAt) + 'ms)', 'warn');
          __rmRecoveryGen++;
          __rmRecoveryActive = false;
        }
        // Startup signals (initial pageshow/focus/heartbeat) fire
        // before the engine has a current BGM; recovering then is
        // meaningless noise and can restart the title BGM. Only
        // recover on them after a real hide/thaw, or past grace.
        var startupSignal = reason === 'pageshow' || reason === 'focus' ||
          String(reason).indexOf('heartbeat') === 0;
        if (startupSignal && !__rmWasHidden &&
            Date.now() - __rmBootAt < 10000) {
          __rmDiagLog('audio resume (' + reason +
            ') skipped (startup grace)');
          return 'ack' + (seq ? ' #' + seq : '') + ' ' + reason +
            ' skipped-startup-grace';
        }
        // Dedupe bursts, but never swallow a signal that arrives
        // after a failed/exhausted recovery: only an in-flight
        // recovery absorbs duplicates (and logs them); manual
        // always supersedes with a fresh generation. A recovery
        // still "active" after 4s is wedged (e.g. a resume that
        // never settled, pre-timeout builds) -- a fresh signal
        // supersedes it instead of being deduped into silence.
        if (__rmRecoveryActive && !manual &&
            Date.now() - __rmRecoveryStartedAt < 4000) {
          __rmDiagLog('audio resume (' + reason +
            ') skipped duplicate (recovery in flight)');
          return 'ack' + (seq ? ' #' + seq : '') + ' ' + reason +
            ' skipped-duplicate';
        }
        if (__rmRecoveryActive && !manual) {
          __rmDiagLog('audio resume (' + reason +
            ') superseding stale recovery (' +
            (Date.now() - __rmRecoveryStartedAt) + 'ms old)',
            'warn');
        }
        var gen = ++__rmRecoveryGen;
        __rmRecoveryActive = true;
        __rmRecoveryStartedAt = Date.now();
        __rmRecoveryT0 = Date.now();
        __rmAudioNeedsReplay = true;
        __rmDiagLog('audio resume (' + reason + ')' +
          (seq ? ' #' + seq : '') + ': states=' +
          __rmCollectContexts().map(function(c) {
            return c.state + '@' + (c.sampleRate || '?');
          }).join(','));
        __rmAttemptResume(gen, 1, false);
        return 'ack' + (seq ? ' #' + seq : '') + ' ' + reason;
      }
      window.__rmResumeAudio = resumeAudio;
      // v2.2 standard-pause strategy (Empo-style): suspend
      // every tracked context and pause media BEFORE iOS
      // tears the output route down in the background, so
      // the return is a clean resume() instead of a
      // "running but peak=0" dead route. Marks needsReplay
      // so the foreground recovery restarts BGM/BGS.
      window.__rmSuspendAudioForBackground = function(reason) {
        var contexts = __rmCollectContexts();
        var states = contexts.map(function(c) {
          return c.state;
        }).join(',');
        __rmAudioNeedsReplay = true;
        __rmWasHidden = true;
        contexts.forEach(function(ctx) {
          if (ctx.state === 'running') {
            try {
              var p = ctx.suspend();
              if (p && p.catch) p.catch(function() {});
            } catch (e) {}
          }
        });
        var media = 0;
        try {
          document.querySelectorAll('video, audio')
            .forEach(function(m) {
              if (!m.paused) { m.pause(); media++; }
            });
        } catch (e) {}
        __rmDiagLog('audio: suspended for background (' +
          reason + ') states=' + states +
          ' mediaPaused=' + media);
        return 'suspended states=' + states;
      };
      // Independent of the recovery state machine: if a context
      // flips to running on its own (system hand-back at 43.4s in
      // the v1.10 log, with no JS resume lines) and a replay is
      // pending, force-restart BGM/BGS directly. Cancelling the
      // in-flight generation prevents a second restart from the
      // state machine moments later.
      function __rmOnContextRunning(ctx) {
        __rmDiagLog('audio: context running (statechange) ' +
          'needsReplay=' + __rmAudioNeedsReplay +
          ' active=' + __rmRecoveryActive);
        if (__rmNativeActive) return;
        if (!__rmAudioNeedsReplay) return;
        if (document.visibilityState === 'hidden') return;
        if (__rmRecoveryActive &&
            Date.now() - __rmRecoveryStartedAt < 4000) {
          // A healthy in-flight recovery will restart BGM itself;
          // restarting here too would double-play/restart it.
          __rmDiagLog('audio: statechange running, recovery in ' +
            'flight will restart BGM');
          return;
        }
        __rmAudioNeedsReplay = false;
        var gen = ++__rmRecoveryGen;
        __rmRecoveryActive = true;
        __rmRecoveryStartedAt = Date.now();
        __rmDiagLog('audio: statechange running -> force ' +
          'restart BGM/BGS (bypassing recovery state machine)');
        __rmNotifyNativeActivate();
        setTimeout(function() {
          if (gen !== __rmRecoveryGen) return;
          var didBgm = __rmForceRestartBgm('statechange-running');
          var didBgs = __rmForceRestartBgs('statechange-running');
          if (!didBgm && !didBgs) {
            __rmDiagLog('unlock: replay skipped ' +
              '(no current Bgm/Bgs in engine)');
            __rmRecoveryActive = false;
            return;
          }
          __rmVerifyBgm(gen, false);
        }, 300);
      }
      function __rmInstallContextStateHooks() {
        __rmCollectContexts().forEach(function(ctx) {
          if (!ctx || ctx.__rmStateHooked ||
              typeof ctx.addEventListener !== 'function') return;
          ctx.__rmStateHooked = true;
          ctx.addEventListener('statechange', function() {
            if (ctx.state === 'running') __rmOnContextRunning(ctx);
            else if (ctx.state === 'interrupted' ||
                     ctx.state === 'suspended') {
              __rmAudioNeedsReplay = true;
            }
          });
        });
      }
      setInterval(__rmInstallContextStateHooks, 500);
      document.addEventListener('visibilitychange', function() {
        if (document.visibilityState === 'visible') {
          resumeAudio('visibilitychange');
        } else {
          __rmWasHidden = true;
          __rmHardResetTried = false;
          __rmAudioNeedsReplay = true;
          __rmDiagLog('audio: page hidden, states=' +
            __rmCollectContexts().map(function(c) {
              return c.state;
            }).join(','));
        }
      });
      // Heartbeat: under LiveContainer the page may be frozen
      // with no visibility/notification delivery at all. A 1s
      // timer that wakes up seconds late means we just thawed;
      // recover immediately. Cheap: one timestamp compare/sec.
      var __rmHeartbeatLast = Date.now();
      setInterval(function() {
        var now = Date.now();
        var gap = now - __rmHeartbeatLast;
        __rmHeartbeatLast = now;
        if (gap > 2500 && Date.now() - __rmBootAt > 10000) {
          resumeAudio('heartbeat-gap-' + gap + 'ms');
        }
      }, 1000);
      window.addEventListener('pageshow', function() {
        resumeAudio('pageshow');
      });
      window.addEventListener('focus', function() {
        resumeAudio('focus');
      });
      function touchUnlock() {
        // Touch only starts recovery when something is actually
        // stuck/stalled/pending; a healthy running game must not
        // replay BGM on every tap.
        var stuck = __rmCollectContexts().some(function(c) {
          return c.state !== 'running';
        });
        if (stuck || __rmAudioNeedsReplay || __rmBgmStalled()) {
          resumeAudio('touch');
        }
      }
      document.addEventListener('touchstart', touchUnlock, true);
      document.addEventListener('touchend', touchUnlock, true);
      document.addEventListener('click', touchUnlock, true);

      // MV/MZ pause when document.hasFocus() is false, which is the
      // initial state inside WKWebView. Treat the game as always active;
      // iOS suspends the whole app in the background anyway.
      var tries = 0;
      var timer = setInterval(function() {
        tries++;
        try {
          if (window.SceneManager && SceneManager.isGameActive &&
              !SceneManager.__rmPlayerPatched) {
            SceneManager.isGameActive = function() { return true; };
            SceneManager.__rmPlayerPatched = true;
            clearInterval(timer);
          }
        } catch (e) {}
        if (tries > 200) clearInterval(timer);
      }, 100);

      // ---- Memory guard: bitmap/texture cache caps ----
      // Device 2026-12-30 (v1.10): a game with ~58k image files
      // (dynamic scenes are PNG sequences) auto-restarted at a
      // Now Loading map change -- WebContent was almost certainly
      // jetsam-killed for memory. MV's CacheMap image cache
      // defaults to ~10M pixels (MZ has no pixel cap at all:
      // its _cache is a plain dict, see __rmIsCacheMap) and
      // Pixi texture GC idles for an hour, so a
      // sequence-heavy game accumulates decoded bitmaps + GPU
      // textures until iOS kills the process. Cap both by device
      // RAM (never raise above the engine default), tighter when
      // the game ships a huge img/ tree. Low-res stays opt-in;
      // the shell menu recommends it for image-heavy games.
      function __rmImageCachePixelLimit() {
        var mb = __rmPhysicalMemoryMB || 0;
        var limit = mb <= 3072 ? 4000000
                  : mb <= 4096 ? 6000000
                  : mb <= 6144 ? 8000000 : 10000000;
        if (__rmImageFileCount >= 10000) {
          // 6M (v1.13) and 3M (v1.14-v1.16) still got
          // jetsam-killed on device, low-res on; sequence
          // frames are large, so cap harder still. Gentle
          // truncate only -- no downsampling/queue (v1.15
          // tiling regression).
          // Ultra-low (v1.25): 1.2M, not lower. One
          // 1440x1008 sequence frame is ~1.45M pixels, so
          // a permanent cap far below that evicts the
          // frame being shown and thrashes decode/reload
          // every animation step; 1.2M keeps roughly the
          // current frame while shedding older ones.
          limit = Math.min(limit,
                           __rmUltraLowRes ? 1200000 : 1500000);
        } else if (__rmUltraLowRes) {
          // Normal games in ultra-low: still cap well
          // under the engine default, no thrash risk at
          // ordinary 816x624 frame sizes.
          limit = Math.min(limit, 4000000);
        }
        return limit;
      }
      // v1.18 canvas cap (low-res only): some plugins raise
      // the logical resolution to 1440x1008, so even at
      // DPR=1 the canvas/render-target backing stores are
      // ~1.45M pixels each and several stack up at scene
      // changes. Cap the BACKING size to a 960x540 pixel
      // budget by clamping Graphics._realScale / renderer
      // resolution. Logical size and Bitmap dimensions are
      // untouched (downsampling bitmaps broke UV tiling,
      // device v1.15 -- never again). MV default 816x624
      // is under the budget and unaffected.
      // Ultra-low budget 640x360 (v1.25): canvas/render
      // targets shrink to ~44% of the low-res backing
      // store. Text/CG get visibly softer; that is the
      // trade the mode exists for. Logical size and
      // Bitmap dimensions stay untouched either way.
      var __rmCanvasBudgetW = __rmUltraLowRes ? 640 : 960;
      var __rmCanvasBudgetH = __rmUltraLowRes ? 360 : 540;
      function __rmCanvasCapScale(w, h) {
        if (!w || !h || w <= 0 || h <= 0) return 1;
        return Math.min(1, __rmCanvasBudgetW / w,
                        Math.sqrt((__rmCanvasBudgetW *
                                   __rmCanvasBudgetH) / (w * h)));
      }
      window.__rmCanvasCapScale = __rmCanvasCapScale;
      var __rmCanvasCapLogged = '';
      function __rmLogCanvasCap(w, h, from, to, via) {
        var key = w + 'x' + h + ' via ' + via;
        if (key === __rmCanvasCapLogged) return;
        __rmCanvasCapLogged = key;
        __rmDiagLog('canvas cap: ' + w + 'x' + h +
          ' scale ' + from + ' -> ' + to.toFixed(3) +
          ' (' + __rmCanvasBudgetW + 'x' + __rmCanvasBudgetH +
          ' budget, via ' + via + ')');
      }
      function __rmInstallCanvasCap() {
        if (!__rmLowRes) return;
        try {
          var g = window.Graphics;
          if (g && typeof g._updateRealScale === 'function' &&
              !g._updateRealScale.__rmWrapped) {
            var origScale = g._updateRealScale;
            var wrappedScale = function() {
              var r = origScale.apply(this, arguments);
              try {
                var w = g.width || g._width;
                var h = g.height || g._height;
                var cap = __rmCanvasCapScale(w, h);
                if (cap < 1 && typeof g._realScale === 'number' &&
                    g._realScale > cap) {
                  __rmLogCanvasCap(w, h, g._realScale, cap,
                                   'Graphics._updateRealScale');
                  g._realScale = cap;
                }
              } catch (e) {}
              return r;
            };
            wrappedScale.__rmWrapped = true;
            g._updateRealScale = wrappedScale;
            __rmDiagLog('low-res canvas cap: hooked ' +
              'Graphics._updateRealScale (' + __rmCanvasBudgetW +
              'x' + __rmCanvasBudgetH + ' budget)');
          }
        } catch (e) {}
        try {
          var renderer = (window.Graphics && Graphics._app &&
                          Graphics._app.renderer) ||
                         (window.Graphics && Graphics._renderer) ||
                         null;
          if (renderer && typeof renderer.resize === 'function' &&
              !renderer.resize.__rmWrapped) {
            var origResize = renderer.resize;
            var wrappedResize = function(w, h) {
              try {
                var cap2 = __rmCanvasCapScale(w, h);
                var res = (typeof renderer.resolution ===
                           'number') ? renderer.resolution : 1;
                if (cap2 < 1 && res > cap2) {
                  __rmLogCanvasCap(w, h, res, cap2,
                                   'renderer.resize');
                  renderer.resolution = cap2;
                }
              } catch (e) {}
              return origResize.apply(this, arguments);
            };
            wrappedResize.__rmWrapped = true;
            renderer.resize = wrappedResize;
            __rmDiagLog('low-res canvas cap: hooked ' +
              'renderer.resize (' + __rmCanvasBudgetW + 'x' +
              __rmCanvasBudgetH + ' budget)');
          }
        } catch (e) {}
      }
      // MV vs MZ image cache shapes differ (device v1.23):
      // MV ImageManager._imageCache is a CacheMap object
      // (_items dict + _lastAccessedItems + numeric limit +
      // _truncateCache). MZ ImageManager._cache is a PLAIN
      // dictionary url -> Bitmap, and MZ ImageManager.isReady()
      // walks Object.values(_cache) calling bitmap.isError()
      // on every entry. Writing limit=8000000 into that dict
      // (as this guard did up to v1.23) makes the engine call
      // isError() on a number and crash at the title. So: only
      // objects with real CacheMap features may receive a
      // limit; a numeric limit ALONE does not qualify (it may
      // be our own earlier pollution), and a polluted numeric
      // limit on a plain dict is deleted, never honoured.
      function __rmIsCacheMap(cache) {
        return !!cache &&
          (typeof cache === 'object' ||
           typeof cache === 'function') &&
          (typeof cache._truncateCache === 'function' ||
           (cache._items && typeof cache._items === 'object') ||
           Array.isArray(cache._lastAccessedItems));
      }
      function __rmCollectImageCaches() {
        var pairs = [];
        function add(name, cache) {
          if (!cache) return;
          for (var i = 0; i < pairs.length; i++) {
            if (pairs[i][1] === cache) return;
          }
          pairs.push([name, cache]);
        }
        if (window.ImageManager) {
          add('ImageManager._imageCache',
              ImageManager._imageCache);
          add('ImageManager._cache', ImageManager._cache);
        }
        if (window.Bitmap) {
          add('Bitmap._imageCache', Bitmap._imageCache);
        }
        return pairs;
      }
      // Remove a numeric limit an older shell wrote into a
      // plain url->Bitmap dict. Returns a note or null.
      function __rmCleanPlainCacheDict(pair) {
        var cache = pair[1];
        if (!__rmIsCacheMap(cache) &&
            Object.prototype.hasOwnProperty.call(cache, 'limit') &&
            typeof cache.limit === 'number') {
          delete cache.limit;
          return 'removed polluted limit from plain dict ' +
            pair[0];
        }
        return null;
      }
      var __rmMemoryGuardApplied = '';
      function __rmInstallMemoryGuard() {
        var notes = [];
        try {
          var limit = __rmImageCachePixelLimit();
          __rmCollectImageCaches().forEach(function(pair) {
            var cache = pair[1];
            if (!__rmIsCacheMap(cache)) {
              var cleaned = __rmCleanPlainCacheDict(pair);
              if (cleaned) notes.push(cleaned);
              return;
            }
            if (typeof cache.limit === 'number' &&
                cache.limit > limit) {
              cache.limit = limit;
              notes.push(pair[0] + '.limit=' + limit);
              if (typeof cache._truncateCache === 'function') {
                try { cache._truncateCache(); } catch (e) {}
              }
            } else if (cache.limit === undefined) {
              // Safe here only because CacheMap features were
              // verified above; a plain dict never reaches this.
              cache.limit = limit;
              notes.push(pair[0] + '.limit=' + limit + ' (was unset)');
            }
          });
          if (window.ImageCache &&
              typeof ImageCache.limit === 'number' &&
              ImageCache.limit > limit) {
            ImageCache.limit = limit;
            notes.push('ImageCache.limit=' + limit);
          }
        } catch (e) {
          __rmDiagLog('memory: image cache cap FAIL ' + e, 'warn');
        }
        try {
          if (window.PIXI && PIXI.settings) {
            // Pixi v4/v5: GC_MAX_IDLE is seconds a texture may sit
            // unused before GC (default 3600). 60s keeps sequence
            // frames from piling up across scene changes.
            // Ultra-low: 5s idle (image-heavy) / 30s
            // (normal). Shorter than that starts evicting
            // textures a looping sequence reuses every
            // few seconds, trading memory for re-decode
            // stutter.
            var gcIdle = __rmUltraLowRes
              ? (__rmImageFileCount >= 10000 ? 5 : 30)
              : (__rmImageFileCount >= 10000 ? 10 : 60);
            if (typeof PIXI.settings.GC_MAX_IDLE === 'number' &&
                PIXI.settings.GC_MAX_IDLE > gcIdle) {
              PIXI.settings.GC_MAX_IDLE = gcIdle;
              notes.push('PIXI GC_MAX_IDLE=' + gcIdle);
            }
            if (PIXI.settings.GC_MODE !== undefined &&
                window.PIXI.GC_MODES &&
                PIXI.GC_MODES.AUTO !== undefined) {
              PIXI.settings.GC_MODE = PIXI.GC_MODES.AUTO;
            }
          }
          var renderer = (window.Graphics && Graphics._app &&
                          Graphics._app.renderer) ||
                         (window.Graphics && Graphics._renderer) || null;
          var gc = renderer && (renderer.textureGC ||
                                renderer.textureGarbageCollector);
          if (gc) {
            var gcIdle2 = __rmUltraLowRes
              ? (__rmImageFileCount >= 10000 ? 5 : 30)
              : (__rmImageFileCount >= 10000 ? 10 : 60);
            if (typeof gc.maxIdle === 'number' &&
                gc.maxIdle > gcIdle2) {
              gc.maxIdle = gcIdle2;
              notes.push('renderer textureGC.maxIdle=' + gcIdle2);
            }
            var gcCheck = __rmUltraLowRes
              ? (__rmImageFileCount >= 10000 ? 30 : 300)
              : (__rmImageFileCount >= 10000 ? 60 : 600);
            if (typeof gc.checkCountMax === 'number' &&
                gc.checkCountMax > gcCheck) {
              gc.checkCountMax = gcCheck;
              notes.push('renderer textureGC.checkCountMax=' +
                         gcCheck);
            }
          }
        } catch (e) {
          __rmDiagLog('memory: pixi GC tuning FAIL ' + e, 'warn');
        }
        var key = notes.join(', ');
        if (key && key !== __rmMemoryGuardApplied) {
          __rmMemoryGuardApplied = key;
          __rmDiagLog('memory guard: ' + key +
            ' (RAM ' + __rmPhysicalMemoryMB + 'MB, imgFiles=' +
            __rmImageFileCount + ')');
        }
      }
      // Native memory warning / manual pressure relief: drop
      // queued image requests and run texture GC. In-use textures
      // are untouched (no clearTextureCache), so no black frames.
      window.__rmClearImageCaches = function(reason) {
        var did = [];
        var hard = /memory-warning|manual/.test(reason || '');
        try {
          if (hard && window.ImageManager &&
              typeof ImageManager.clearRequest === 'function') {
            ImageManager.clearRequest();
            did.push('ImageManager.clearRequest');
          }
        } catch (e) {}
        try {
          __rmCollectImageCaches().forEach(function(pair) {
            var cache = pair[1];
            if (!__rmIsCacheMap(cache)) {
              // Plain MZ dict: nothing to truncate, but do
              // scrub any polluted limit before the engine
              // walks the dict (see __rmIsCacheMap note).
              var cleaned = __rmCleanPlainCacheDict(pair);
              if (cleaned) did.push(cleaned);
              return;
            }
            // Gentle: truncate only down to the cap, never zero
            // it. Zeroing evicted current-scene textures too and
            // left black/tiled frames (device v1.15). LRU order
            // means the oldest (previous scene) entries go first.
            try {
              if (typeof cache._truncateCache === 'function') {
                cache._truncateCache();
                did.push('imageCache._truncateCache(cap=' +
                         cache.limit + ')');
              }
            } catch (e) {}
          });
        } catch (e) {}
        try {
          var renderer = (window.Graphics && Graphics._app &&
                          Graphics._app.renderer) ||
                         (window.Graphics && Graphics._renderer) || null;
          var gc = renderer && (renderer.textureGC ||
                                renderer.textureGarbageCollector);
          if (gc && typeof gc.run === 'function') {
            gc.run();
            did.push('textureGC.run');
          }
        } catch (e) {}
        __rmDiagLog('memory: clear image caches (' + reason + ') -> ' +
          (did.length ? did.join(', ') : 'nothing available'),
          did.length ? 'info' : 'warn');
        return did.join(',');
      };
      // Native may learn the img count after bootstrap ran
      // (restored game, count never persisted: imgFiles=0 on
      // device v1.13). Accept late updates and re-apply caps.
      window.__rmSetImageFileCount = function(n) {
        if (typeof n === 'number' && n > __rmImageFileCount) {
          __rmImageFileCount = n;
          __rmDiagLog('memory: imgFiles updated to ' + n);
          __rmInstallMemoryGuard();
        }
        return __rmImageFileCount;
      };
      // Set every image-cache limit at once + truncate.
      // Used for the temporary map-change tier below.
      function __rmSetImageCacheLimit(limit, reason) {
        var did = [];
        try {
          __rmCollectImageCaches().forEach(function(pair) {
            var cache = pair[1];
            if (!__rmIsCacheMap(cache)) {
              // Plain MZ url->Bitmap dict: setting limit here
              // is exactly the v1.23 title crash. Scrub any
              // earlier pollution instead, set nothing.
              var cleaned = __rmCleanPlainCacheDict(pair);
              if (cleaned) did.push(cleaned);
              return;
            }
            cache.limit = limit;
            if (typeof cache._truncateCache === 'function') {
              try { cache._truncateCache(); } catch (e) {}
            }
            did.push(pair[0] + '.limit=' + limit);
          });
          // MV-only static; only lower it when it already
          // exists as a number, never create the property.
          if (window.ImageCache &&
              typeof ImageCache.limit === 'number') {
            ImageCache.limit = limit;
            did.push('ImageCache.limit=' + limit);
          }
        } catch (e) {
          __rmDiagLog('memory: set cache limit FAIL ' + e,
                      'warn');
        }
        __rmDiagLog('memory: image cache limit -> ' + limit +
          ' (' + reason + ') ' +
          (did.length ? did.join(', ') : 'no caches yet'));
        return limit;
      }
      window.__rmSetImageCacheLimit = __rmSetImageCacheLimit;
      // Scene/map change is the jetsam moment (Now Loading), but
      // cleanup must be gentle and deferred (see below).
      function __rmInstallSceneMemoryHooks() {
        try {
          var dm = window.DataManager;
          if (dm && typeof dm.loadMapData === 'function' &&
              !dm.loadMapData.__rmWrapped) {
            var origLoad = dm.loadMapData;
            var wrappedLoad = function(mapId) {
              // v1.18 pre-clean BEFORE the new map loads
              // (last-chapter Now Loading still jetsam'd at
              // the 1.5M cap): free static audio buffers and
              // drop the image cache to a temporary 750k
              // tier so old-scene bitmaps are evicted before
              // the incoming peak, then restore the normal
              // cap once loaded. LRU truncate only; current
              // textures are the most-recently-used and go
              // last. No bitmap resizing (v1.15 regression).
              var normalLimit = __rmImageCachePixelLimit();
              // Ultra-low pre-clean goes to 500k: it only
              // lasts for the map load, so the thrash risk
              // of a sub-frame cap does not apply -- the
              // incoming scene re-warms the cache after.
              var tempLimit = Math.min(normalLimit,
                __rmUltraLowRes ? 500000 : 750000);
              __rmDiagLog('memory: loadMapData ' + mapId +
                ' pre-clean tempLimit=' + tempLimit +
                ' normalLimit=' + normalLimit);
              window.__rmClearAudioCaches(
                'loadMapData-pre ' + mapId);
              if (tempLimit < normalLimit) {
                __rmSetImageCacheLimit(tempLimit,
                  'loadMapData-pre ' + mapId);
              }
              var result = origLoad.apply(this, arguments);
              var polls = 0;
              var iv = setInterval(function() {
                polls++;
                var loaded = false;
                try {
                  loaded = (typeof dm.isMapLoaded === 'function')
                    ? dm.isMapLoaded() : !!window.$dataMap;
                } catch (e) {}
                if (loaded || polls > 120) {
                  clearInterval(iv);
                  __rmDiagLog('memory: loadMapData ' + mapId +
                    ' loaded=' + loaded + ', deferred cleanup');
                  if (tempLimit < normalLimit) {
                    __rmSetImageCacheLimit(normalLimit,
                      'loadMapData-restore ' + mapId);
                  }
                  window.__rmClearImageCaches(
                    'loadMapData-deferred ' + mapId);
                  window.__rmClearAudioCaches(
                    'loadMapData-deferred ' + mapId);
                }
              }, 250);
              return result;
            };
            wrappedLoad.__rmWrapped = true;
            dm.loadMapData = wrappedLoad;
            __rmDiagLog('memory: hooked DataManager.loadMapData');
          }
        } catch (e) {}
        try {
          var smap = window.Scene_Map;
          if (smap && smap.prototype &&
              typeof smap.prototype.terminate === 'function' &&
              !smap.prototype.terminate.__rmWrapped) {
            var origTerm = smap.prototype.terminate;
            var wrappedTerm = function() {
              var r = origTerm.apply(this, arguments);
              // After terminate the scene is gone; gentle truncate
              // cannot hurt current textures. create is NOT hooked:
              // clearing there hit the incoming scene.
              window.__rmClearImageCaches('Scene_Map.terminate');
              return r;
            };
            wrappedTerm.__rmWrapped = true;
            smap.prototype.terminate = wrappedTerm;
            __rmDiagLog('memory: hooked Scene_Map.terminate');
          }
        } catch (e) {}
      }
      // Decoded BGM PCM is tens of MB per track; MV keeps static
      // buffers around. Release non-current static audio buffers
      // on map change / memory pressure.
      window.__rmClearAudioCaches = function(reason) {
        var freed = 0;
        try {
          var am = window.AudioManager;
          // _staticBuffers is an MV/MZ array when present;
          // never assume the shape on other engines/plugins.
          if (am && Array.isArray(am._staticBuffers)) {
            am._staticBuffers.forEach(function(buf) {
              try {
                if (buf && buf !== am._bgmBuffer &&
                    buf !== am._bgsBuffer &&
                    typeof buf.stop === 'function') {
                  buf.stop(); freed++;
                }
              } catch (e) {}
            });
            am._staticBuffers = [];
          }
        } catch (e) {}
        __rmDiagLog('memory: clear audio caches (' + reason +
          ') freed=' + freed);
        return freed;
      };

      // v1.16 rollback: v1.15 image-load queue (placeholder
      // Bitmap field copy) and >1024px downsampling caused
      // tiled/garbled title art on device -- the engine slices
      // bitmaps by original dimensions, so resizing the canvas
      // breaks UVs, and placeholder copies break textures.
      // Both removed entirely; memory relief stays gentle
      // (cache cap + deferred truncate + texture GC only).
      // JS heap visibility (WKWebView may not expose
      // performance.memory; log once either way).
      var __rmHeapLogged = false;
      setInterval(function() {
        try {
          if (window.performance && performance.memory &&
              performance.memory.usedJSHeapSize) {
            __rmDiagLog('memory: JS heap used=' +
              Math.round(performance.memory.usedJSHeapSize /
                         1048576) + 'MB limit=' +
              Math.round((performance.memory
                .jsHeapSizeLimit || 0) / 1048576) + 'MB');
            __rmHeapLogged = true;
          } else if (!__rmHeapLogged) {
            __rmHeapLogged = true;
            __rmDiagLog('memory: performance.memory ' +
              'unavailable in this WebView');
          }
        } catch (e) {}
      }, 10000);
      // Preload-plugin guard: sequence-heavy games often ship
      // a preload plugin that reserves hundreds of pictures at
      // boot, blowing the memory peak before play starts.
      // Identify it by counting reserveBitmap calls from
      // Scene_Boot on; beyond a boot budget, skip the actual
      // reservation (return an empty bitmap) -- the scene
      // loads the picture normally when it really needs it.
      // This is NOT the v1.15 load queue/downsampling: normal
      // scene image loading is untouched.
      var __rmReserveCount = 0, __rmReserveSkipped = 0;
      var __rmReserveWindowStart = Date.now();
      function __rmInstallPreloadGuard() {
        try {
          var sb = window.Scene_Boot;
          if (sb && sb.prototype &&
              typeof sb.prototype.create === 'function' &&
              !sb.prototype.create.__rmWrapped) {
            var origBoot = sb.prototype.create;
            var wrappedBoot = function() {
              __rmDiagLog('memory: Scene_Boot.create ' +
                '(preload watch started)');
              var r = origBoot.apply(this, arguments);
              setTimeout(function() {
                __rmDiagLog('memory: preload reserve count=' +
                  __rmReserveCount + ' skipped=' +
                  __rmReserveSkipped + ' (5s after boot)');
              }, 5000);
              return r;
            };
            wrappedBoot.__rmWrapped = true;
            sb.prototype.create = wrappedBoot;
            __rmDiagLog('memory: hooked Scene_Boot.create');
          }
        } catch (e) {}
        try {
          var im = window.ImageManager;
          if (im && typeof im.reserveBitmap === 'function' &&
              !im.reserveBitmap.__rmWrapped) {
            var origReserve = im.reserveBitmap;
            var wrappedReserve = function() {
              __rmReserveCount++;
              var inBootWindow =
                Date.now() - __rmReserveWindowStart < 60000;
              if (__rmImageFileCount >= 10000 && inBootWindow &&
                  __rmReserveCount >
                    (__rmUltraLowRes ? 30 : 60)) {
                __rmReserveSkipped++;
                if (__rmReserveSkipped === 1 ||
                    __rmReserveSkipped % 100 === 0) {
                  __rmDiagLog('memory: preload reserve ' +
                    'throttled count=' + __rmReserveCount +
                    ' skipped=' + __rmReserveSkipped, 'warn');
                }
                try {
                  if (typeof im.loadEmptyBitmap === 'function') {
                    return im.loadEmptyBitmap();
                  }
                } catch (e) {}
                // No empty-bitmap factory: fall through to the
                // real reserve rather than returning undefined
                // into plugin code.
              }
              return origReserve.apply(this, arguments);
            };
            wrappedReserve.__rmWrapped = true;
            im.reserveBitmap = wrappedReserve;
            __rmDiagLog('memory: hooked ' +
              'ImageManager.reserveBitmap (preload count/throttle)');
          }
        } catch (e) {}
      }
      setInterval(function() {
        __rmInstallCanvasCap();
        __rmInstallMemoryGuard();
        __rmInstallSceneMemoryHooks();
        __rmInstallPreloadGuard();
      }, 1000);

      // ---- Engine error capture + plugin compat shims ----
      // Device log 2026-12-30 (v1.9): a crash showed only a stack
      // (YEP error page console.errors the stack; Safari stacks
      // carry no message), so the actual TypeError text never
      // reached the diagnostics log. Hook the engine's own error
      // entry points and log name+message before delegating.
      // Same crash: Drill global-save delayed storage touched
      // DrillUp.g_COGS_* fields that were never initialised in
      // web mode. Fill only missing fields, and wrap the Drill
      // save/load entry points so a global-save failure degrades
      // to a log line instead of killing the game. Generic
      // plugin compat, not game-specific. Polled because engine
      // and plugins load after this document-start script, and
      // plugins may replace SceneManager.onError after we wrap
      // it (re-wrap if the function identity changes).
      function __rmCompatLog(msg, level) { __rmDiagLog(msg, level); }
      function __rmInstallCompat() {
        var pending = false;
        try {
          var g = window.Graphics;
          if (g && typeof g.printError === 'function') {
            if (!g.printError.__rmWrapped) {
              var origPrint = g.printError;
              var wrappedPrint = function(name, message) {
                __rmCompatLog('engine printError: ' +
                  String(name || 'Error') + ': ' +
                  String(message || '(no message)'), 'error');
                return origPrint.apply(this, arguments);
              };
              wrappedPrint.__rmWrapped = true;
              g.printError = wrappedPrint;
            }
          } else { pending = true; }
        } catch (e) {}
        try {
          var sm = window.SceneManager;
          if (sm && typeof sm.onError === 'function') {
            if (!sm.onError.__rmWrapped) {
              var origOnError = sm.onError;
              var wrappedOnError = function(e) {
                var head = 'unknown';
                try {
                  head = String((e && e.name) || 'Error') + ': ' +
                    String((e && e.message) || e || '(no message)');
                  if (e && e.stack) {
                    head += ' | ' + String(e.stack).split('\n')
                      .filter(function(l) { return l.trim(); })
                      .slice(0, 3).join(' | ');
                  }
                } catch (e2) {}
                __rmCompatLog('engine onError: ' + head, 'error');
                return origOnError.apply(this, arguments);
              };
              wrappedOnError.__rmWrapped = true;
              sm.onError = wrappedOnError;
            }
          } else { pending = true; }
        } catch (e) {}
        try {
          var du = window.DrillUp;
          if (du && typeof du === 'object') {
            var filled = [];
            if (du.g_COGS_time === undefined) {
              du.g_COGS_time = 0; filled.push('g_COGS_time=0');
            }
            if (du.g_COGS_saveTimeDelay === undefined) {
              du.g_COGS_saveTimeDelay = 60;
              filled.push('g_COGS_saveTimeDelay=60');
            }
            if (du.g_COGS_fileIdSeq === undefined) {
              du.g_COGS_fileIdSeq = [];
              filled.push('g_COGS_fileIdSeq=[]');
            }
            if (filled.length) {
              __rmCompatLog('compat: DrillUp filled missing ' +
                filled.join(', '), 'warn');
            }
          }
        } catch (e) {}
        try {
          var stm = window.StorageManager;
          if (stm) {
            [['drill_COGS_saveFile', false],
             ['drill_COGS_saveData', false],
             ['drill_COGS_loadFile', null],
             ['drill_COGS_loadData', null]].forEach(function(pair) {
              var fnName = pair[0], fallback = pair[1];
              var orig = stm[fnName];
              if (typeof orig === 'function' && !orig.__rmWrapped) {
                var wrapped = function() {
                  try {
                    return orig.apply(this, arguments);
                  } catch (e) {
                    __rmCompatLog('compat: StorageManager.' +
                      fnName + ' FAIL ' +
                      String((e && e.name) || 'Error') + ': ' +
                      String((e && e.message) || e) +
                      ' (returning ' + fallback + ')', 'error');
                    return fallback;
                  }
                };
                wrapped.__rmWrapped = true;
                stm[fnName] = wrapped;
                __rmCompatLog('compat: wrapped StorageManager.' +
                  fnName + ' with try/catch');
              }
            });
            // "Save data too big!" is MV's size warning
            // (compressed >= 200000 chars); MV still writes, and
            // our localStorage shim never throws quota, so the
            // warning alone is benign. But if save() itself
            // throws (plugin hook, quota in a non-shim path),
            // fall back to writing the compressed save straight
            // through the shim instead of crashing the scene.
            if (typeof stm.save === 'function' &&
                !stm.save.__rmWrapped) {
              var origSave = stm.save;
              var wrappedSave = function(savefileId, contents) {
                try {
                  return origSave.apply(this, arguments);
                } catch (e) {
                  __rmCompatLog('compat: StorageManager.save FAIL ' +
                    String((e && e.name) || 'Error') + ': ' +
                    String((e && e.message) || e) +
                    '; direct shim write', 'error');
                  try {
                    var key = (typeof stm.webStorageKey ===
                      'function')
                      ? stm.webStorageKey(savefileId)
                      : 'RPG File' + savefileId;
                    var json = (window.JsonEx &&
                      typeof JsonEx.stringify === 'function')
                      ? JsonEx.stringify(contents)
                      : JSON.stringify(contents);
                    var data = (window.LZString &&
                      typeof LZString.compressToBase64 ===
                        'function')
                      ? LZString.compressToBase64(json) : json;
                    window.localStorage.setItem(key, data);
                    __rmCompatLog('compat: direct save ok key=' +
                      key + ' ' + data.length + ' chars');
                    return true;
                  } catch (e2) {
                    __rmCompatLog('compat: direct save FAIL ' +
                      String((e2 && e2.message) || e2), 'error');
                    return false;
                  }
                }
              };
              wrappedSave.__rmWrapped = true;
              stm.save = wrappedSave;
            }
          } else { pending = true; }
        } catch (e) {}
        try {
          // Empty-name audio guard (device log 2026-12-30 v1.22):
          // a game/plugin repeatedly played an ME with an empty
          // name, the engine fetched audio/me/.ogg, got a 404 and
          // blocked on its Retry dialog every frame. An empty
          // track name means "nothing to play": skip it here
          // instead of letting it reach the loader. Normal names
          // pass through untouched (this/arguments preserved), so
          // audio-recovery replay of the current BGM is unaffected.
          // The scheme handler also answers empty-name audio
          // requests with silence as a second layer for direct
          // createBuffer callers. Generic MV/MZ compat.
          var am = window.AudioManager;
          if (am) {
            if (!window.__rmEmptyAudioSkips) {
              window.__rmEmptyAudioSkips = {};
            }
            [['playBgm', 'stopBgm'], ['playBgs', 'stopBgs'],
             ['playMe', 'stopMe'], ['playSe', null]]
              .forEach(function(pair) {
              var fnName = pair[0], stopName = pair[1];
              var orig = am[fnName];
              if (typeof orig !== 'function') {
                pending = true;
                return;
              }
              if (orig.__rmEmptyNameGuarded) return;
              var wrapped = function(audio) {
                var name = audio && audio.name;
                if (typeof name !== 'string' ||
                    name.trim() === '') {
                  var skips = window.__rmEmptyAudioSkips;
                  skips[fnName] = (skips[fnName] || 0) + 1;
                  if (skips[fnName] === 1 ||
                      skips[fnName] % 100 === 0) {
                    __rmCompatLog('compat: skipped empty-name ' +
                      'AudioManager.' + fnName + ' x' +
                      skips[fnName] + ' (aggregated)', 'warn');
                  }
                  // Empty BGM/BGS/ME means "no track": stop the
                  // current one like the engine would, instead
                  // of leaving it playing. SE just skips.
                  if (stopName &&
                      typeof am[stopName] === 'function') {
                    try { am[stopName](); } catch (e2) {}
                  }
                  return undefined;
                }
                return orig.apply(this, arguments);
              };
              wrapped.__rmEmptyNameGuarded = true;
              wrapped.__rmWrapped = true;
              // Preserve the fallback-supersede marker so that
              // hook does not wrap us again (see playBgm hook).
              if (orig.__rmFallbackWrapped) {
                wrapped.__rmFallbackWrapped = true;
              }
              am[fnName] = wrapped;
            });
          } else { pending = true; }
        } catch (e) {}
        return pending;
      }
      var __rmCompatTries = 0;
      var __rmCompatTimer = setInterval(function() {
        __rmCompatTries++;
        var pending = true;
        try { pending = __rmInstallCompat(); } catch (e) {}
        // Keep polling a while even after first install: plugins
        // load late and may replace onError / add DrillUp fields.
        if (__rmCompatTries > 600) clearInterval(__rmCompatTimer);
      }, 100);

      // Virtual keys (2026-12-30: buttons showed but taps did
      // nothing on device). Belt and braces: dispatch a complete
      // synthetic KeyboardEvent to document AND window (engines
      // and plugins listen in both places), and write the MV/MZ
      // Input state directly so a plugin remapping keyMapper or
      // swallowing synthetic events cannot eat the press. State
      // stays true from keydown until keyup, so long-pressing a
      // direction keeps walking. Every injection is logged.
      // v1.17: v1.16 sent Enter+Z+Space for confirm; each
      // _onKeyDown overwrote _latestButton (log: keydown
      // latest=ok, keyup latest=z) and the title scene never
      // acted. Send ONE key per action now (confirm=Enter 13,
      // cancel/menu=Escape 27), hold it at least ~50ms (2+
      // frames, so isTriggered is seen even on a fast tap),
      // keep _latestButton until after the next frame, and
      // double-insure confirm with a TouchInput centre tap.
      var __rmKeyDownAt = {};
      var __rmKeyUpTimers = {};
      function __rmTouchCentre(down) {
        try {
          var ti = window.TouchInput;
          var cx = Math.round(((window.Graphics &&
            Graphics.width) || window.innerWidth || 816) / 2);
          var cy = Math.round(((window.Graphics &&
            Graphics.height) || window.innerHeight || 624) / 2);
          if (ti) {
            ti._x = cx; ti._y = cy;
            if (down) {
              ti._triggered = true;
              ti._pressedTime = Date.now();
              if (typeof ti._onTriggerDown === 'function') {
                ti._onTriggerDown(cx, cy);
                return 'touch-centre _onTriggerDown ' +
                  cx + ',' + cy;
              }
              if (typeof ti._onTouchStart === 'function') {
                ti._onTouchStart({ touches: [{
                  pageX: cx, pageY: cy, clientX: cx,
                  clientY: cy }], preventDefault: function() {} });
                return 'touch-centre _onTouchStart ' +
                  cx + ',' + cy;
              }
              return 'touch-centre state-only ' + cx + ',' + cy;
            }
            if (typeof ti._onTriggerUp === 'function') {
              ti._onTriggerUp(cx, cy);
              return 'touch-centre _onTriggerUp ' + cx + ',' + cy;
            }
            if (typeof ti._onTouchEnd === 'function') {
              ti._onTouchEnd({ changedTouches: [{
                pageX: cx, pageY: cy, clientX: cx,
                clientY: cy }], preventDefault: function() {} });
              return 'touch-centre _onTouchEnd ' + cx + ',' + cy;
            }
            return 'touch-centre up state-only ' + cx + ',' + cy;
          }
        } catch (e) {
          return 'touch-centre FAIL ' + e;
        }
        return 'touch-centre no-TouchInput';
      }
      function __rmKeyInject(type, key, code, keyCode, name) {
        var down = (type === 'keydown');
        // One key per action; no variant fan-out.
        var single = {
          ok: ['Enter', 'Enter', 13],
          cancel: ['Escape', 'Escape', 27],
          escape: ['Escape', 'Escape', 27],
          menu: ['Escape', 'Escape', 27],
          shift: ['Shift', 'ShiftLeft', 16]
        };
        var states = {
          ok: ['ok'], cancel: ['cancel', 'escape'],
          escape: ['escape', 'menu'], menu: ['menu', 'escape'],
          shift: ['shift']
        };
        var k = single[name] || [key, code, keyCode];
        try {
          var e = new KeyboardEvent(type, { key: k[0], code: k[1],
                                            bubbles: true,
                                            cancelable: true,
                                            repeat: false });
          Object.defineProperty(e, 'keyCode',
            { get: function() { return k[2]; } });
          Object.defineProperty(e, 'which',
            { get: function() { return k[2]; } });
          document.dispatchEvent(e);
          window.dispatchEvent(e);
        } catch (err) {
          __rmDiagLog('virtual key dispatch FAIL ' + err, 'error');
        }
        var inputState = 'no-Input';
        // Custom keyboard buttons (v2.1): Input._onKeyDown
        // maps keyCode via keyMapper itself; only set
        // _latestButton for names the engine knows, or
        // a custom 'custom-KeyA' would poison isTriggered
        // polling for real buttons.
        var knownLatest = ['ok', 'cancel', 'escape',
          'menu', 'shift', 'up', 'down', 'left', 'right'];
        var latest = (name === 'menu' || name === 'escape' ||
                      name === 'cancel') ? 'escape'
          : (knownLatest.indexOf(name) >= 0 ? name : null);
        try {
          if (window.Input && name) {
            var ev = { keyCode: k[2], which: k[2],
                       key: k[0], code: k[1],
                       preventDefault: function() {},
                       stopPropagation: function() {} };
            if (down && typeof Input._onKeyDown === 'function') {
              try { Input._onKeyDown(ev); } catch (e3) {
                __rmDiagLog('virtual key _onKeyDown FAIL ' + e3,
                            'warn');
              }
            }
            if (!down && typeof Input._onKeyUp === 'function') {
              try { Input._onKeyUp(ev); } catch (e4) {
                __rmDiagLog('virtual key _onKeyUp FAIL ' + e4,
                            'warn');
              }
            }
            if (Input._currentState) {
              (states[name] || [name]).forEach(function(n) {
                Input._currentState[n] = down;
              });
            }
            if (down) {
              if (latest) Input._latestButton = latest;
              Input._pressedTime = Date.now();
            } else if (latest) {
              // Keep _latestButton past the next frame: the
              // scene polls isTriggered once per frame and a
              // same-tick keyup erased it before any poll.
              Input._latestButton = latest;
              var clearLatest = function() {
                if (window.Input &&
                    Input._latestButton === latest &&
                    !__rmKeyDownAt[name]) {
                  Input._latestButton = null;
                  __rmDiagLog('virtual key latest cleared ' +
                    name + ' (after frame)');
                }
              };
              if (typeof requestAnimationFrame === 'function') {
                requestAnimationFrame(function() {
                  setTimeout(clearLatest, 20);
                });
              } else {
                setTimeout(clearLatest, 40);
              }
            }
            inputState = 'Input.' + name + '=' + down +
              ' latest=' + Input._latestButton;
          }
        } catch (err2) {
          inputState = 'Input FAIL ' + err2;
        }
        var touchNote = '';
        if (name === 'ok') {
          touchNote = ' ' + __rmTouchCentre(down);
        }
        __rmDiagLog('virtual key ' + type + ' ' + (name || key) +
                    ' keyCodes=' + k[2] + ' ' + inputState +
                    touchNote);
        return 'key ' + type + ' ' + (name || key) + ' ' +
          inputState + touchNote;
      }
      window.__rmKey = function(type, key, code, keyCode, name) {
        var triggerKey = (name === 'ok' || name === 'cancel' ||
                          name === 'escape' || name === 'menu');
        if (type === 'keydown') {
          if (__rmKeyUpTimers[name]) {
            clearTimeout(__rmKeyUpTimers[name]);
            __rmKeyUpTimers[name] = null;
          }
          __rmKeyDownAt[name] = Date.now();
          return __rmKeyInject(type, key, code, keyCode, name);
        }
        // keyup: trigger keys stay down at least 50ms so the
        // scene gets 2+ frames to see isTriggered, even when
        // the native button tap was near-instant.
        var heldMs = __rmKeyDownAt[name]
          ? Date.now() - __rmKeyDownAt[name] : 999;
        __rmKeyDownAt[name] = null;
        if (triggerKey && heldMs < 50) {
          var wait = 50 - heldMs;
          __rmDiagLog('virtual key keyup ' + name +
            ' deferred ' + wait + 'ms (held ' + heldMs +
            'ms, min 50ms)');
          __rmKeyUpTimers[name] = setTimeout(function() {
            __rmKeyUpTimers[name] = null;
            __rmKeyInject('keyup', key, code, keyCode, name);
          }, wait);
          return 'key keyup ' + name + ' deferred ' + wait + 'ms';
        }
        return __rmKeyInject(type, key, code, keyCode, name);
      };
      // ---- FPS + memory stats and diagnostics overlay ----
      // v1.25: rendered NATIVELY (UILabel/UITextView above
      // the WKWebView). The old JS divs kept ending up
      // covered by the game canvas after a restart/reload
      // (z-index games with plugin canvases), forcing a
      // manual re-toggle every time. JS now only counts
      // FPS, estimates cache memory and ships data over
      // the rmOverlay bridge; the div renderer below is a
      // fallback for contexts without the native bridge.
      function __rmHasNativeOverlay() {
        try {
          return !!(window.webkit &&
                    window.webkit.messageHandlers &&
                    window.webkit.messageHandlers.rmOverlay);
        } catch (e) { return false; }
      }
      function __rmPostOverlay(payload) {
        try {
          if (__rmHasNativeOverlay()) {
            window.webkit.messageHandlers.rmOverlay
              .postMessage(payload);
            return true;
          }
        } catch (e) {}
        return false;
      }
      // Honest memory estimate: WKWebView's WebContent is
      // a separate process and performance.memory is
      // unavailable here (device log), so JS cannot know
      // its own total. What it CAN sum is decoded bitmap
      // / texture / canvas backing pixels (x4 bytes).
      // Bitmaps and their GPU textures may double-count;
      // the native label marks this as an estimate.
      window.__rmMemoryEstimate = function() {
        var seen = (typeof Set === 'function') ? new Set() : null;
        var pixels = 0, items = 0;
        function addBitmap(b) {
          try {
            if (!b || typeof b !== 'object') return;
            if (seen) {
              if (seen.has(b)) return;
              seen.add(b);
            }
            var w = b.width, h = b.height;
            if (typeof w === 'number' && typeof h === 'number' &&
                w > 0 && h > 0 && w < 20000 && h < 20000) {
              pixels += w * h;
              items++;
            }
          } catch (e) {}
        }
        try {
          __rmCollectImageCaches().forEach(function(pair) {
            var cache = pair[1];
            var dict = cache._items || cache;
            if (!dict || typeof dict !== 'object') return;
            var keys = Object.keys(dict);
            // Bound the walk: this runs once a second.
            for (var i = 0; i < keys.length && i < 2000; i++) {
              var v = dict[keys[i]];
              addBitmap(v && v.bitmap ? v.bitmap : v);
            }
          });
        } catch (e) {}
        try {
          var utils = window.PIXI && PIXI.utils;
          [utils && utils.TextureCache,
           utils && utils.BaseTextureCache].forEach(
            function(dict) {
              if (!dict || typeof dict !== 'object') return;
              var keys = Object.keys(dict);
              for (var i = 0; i < keys.length && i < 2000; i++) {
                var t = dict[keys[i]];
                addBitmap(t && t.baseTexture ? t.baseTexture : t);
              }
            });
        } catch (e) {}
        var canvasPixels = 0;
        try {
          var canvases = document.querySelectorAll('canvas');
          for (var i = 0; i < canvases.length; i++) {
            canvasPixels += (canvases[i].width || 0) *
                            (canvases[i].height || 0);
          }
        } catch (e) {}
        var mb = function(px) {
          return Math.round(px * 4 / 1048576 * 10) / 10;
        };
        return { cacheMB: mb(pixels), canvasMB: mb(canvasPixels),
                 items: items };
      };
      window.__rmMemorySnapshot = function() {
        try {
          var m = window.__rmMemoryEstimate();
          return 'cache~' + m.cacheMB + 'MB canvas~' +
                 m.canvasMB + 'MB items=' + m.items +
                 ' mode=' + __rmResolutionMode;
        } catch (e) { return 'memory estimate unavailable'; }
      };
      // FPS counting: rAF-counted, stats shipped ~1x/sec.
      var fpsDiv = null, fpsRaf = 0, fpsFrames = 0, fpsLast = 0;
      var fpsValue = null, fpsOn = false, fpsLastPost = 0;
      function __rmFpsLoop(now) {
        if (!fpsOn) return;
        fpsFrames++;
        if (now - fpsLast >= 500) {
          fpsValue = Math.round(
            fpsFrames * 1000 / (now - fpsLast));
          fpsFrames = 0;
          fpsLast = now;
          if (fpsDiv) fpsDiv.textContent = fpsValue + ' FPS';
        }
        if (__rmHasNativeOverlay() &&
            now - fpsLastPost >= 1000) {
          fpsLastPost = now;
          var m = { cacheMB: null, canvasMB: null };
          try { m = window.__rmMemoryEstimate(); } catch (e) {}
          __rmPostOverlay({ type: 'stats', fps: fpsValue,
                            cacheMB: m.cacheMB,
                            canvasMB: m.canvasMB });
        }
        fpsRaf = requestAnimationFrame(__rmFpsLoop);
      }
      window.__rmSetFps = function(on) {
        if (on) {
          if (fpsOn) {
            __rmDiagLog('fps overlay on (already shown)');
            return 'fps on (already)';
          }
          fpsOn = true;
          fpsFrames = 0;
          fpsValue = null;
          fpsLast = performance.now();
          fpsLastPost = 0;
          if (!__rmHasNativeOverlay()) {
            // Fallback div (no native bridge): top-left,
            // re-attached by the keeper interval below if
            // the game replaces body children.
            fpsDiv = document.createElement('div');
            fpsDiv.textContent = '-- FPS';
            fpsDiv.style.cssText = 'position:fixed;' +
              'left:calc(env(safe-area-inset-left, 0px) + 8px);' +
              'top:calc(env(safe-area-inset-top, 0px) + 6px);' +
              'z-index:2147483647 !important;pointer-events:none;' +
              'min-width:56px;min-height:18px;text-align:center;' +
              'font:12px monospace;color:#7cfc00;' +
              'background:rgba(0,0,0,0.65);padding:2px 6px;' +
              'border-radius:4px;';
            document.documentElement.appendChild(fpsDiv);
          }
          fpsRaf = requestAnimationFrame(__rmFpsLoop);
          __rmDiagLog('fps overlay on');
          return 'fps on';
        }
        fpsOn = false;
        if (fpsRaf) cancelAnimationFrame(fpsRaf);
        fpsRaf = 0;
        if (fpsDiv && fpsDiv.parentNode) {
          fpsDiv.parentNode.removeChild(fpsDiv);
        }
        fpsDiv = null;
        __rmDiagLog('fps overlay off');
        return 'fps off';
      };
      if (__rmFpsDefault) {
        if (document.body) { window.__rmSetFps(true); }
        else {
          document.addEventListener('DOMContentLoaded', function() {
            window.__rmSetFps(true);
          });
        }
      }
      // Diagnostics overlay: last 15 entries. Native
      // UITextView when the bridge exists (throttled
      // posts, errors flush immediately); div fallback
      // otherwise. Log capture lives in the diagnostics
      // script (window.__rmDiagLog ring buffer, 400).
      var diagDiv = null, diagOn = false, diagLastPost = 0;
      var diagPostTimer = null;
      function diagEscape(t) {
        return String(t).replace(/&/g, '&amp;').replace(/</g, '&lt;');
      }
      window.__rmDiagIsOn = function() { return diagOn; };
      function __rmPostDiagLines() {
        diagLastPost = Date.now();
        var log = window.__rmDiagLog || [];
        var lines = log.slice(-15).map(function(e) {
          var text = '[' + e.t.toFixed(1) + 's] ' + e.msg;
          if (text.length > 160) text = text.slice(0, 160) + '…';
          return { level: e.level, text: text };
        });
        __rmPostOverlay({ type: 'diag', on: true, lines: lines });
      }
      window.__rmRenderDiag = function() {
        if (!diagOn) return;
        if (__rmHasNativeOverlay()) {
          var wait = 250 - (Date.now() - diagLastPost);
          if (wait <= 0) {
            __rmPostDiagLines();
          } else if (!diagPostTimer) {
            diagPostTimer = setTimeout(function() {
              diagPostTimer = null;
              if (diagOn) __rmPostDiagLines();
            }, wait);
          }
          return;
        }
        if (!diagDiv) return;
        var log = window.__rmDiagLog || [];
        var lines = log.slice(-15).map(function(e) {
          var color = e.level === 'error' ? '#ff6b6b'
                    : e.level === 'warn' ? '#ffd93d' : '#ffffff';
          var text = '[' + e.t.toFixed(1) + 's] ' + e.msg;
          if (text.length > 110) text = text.slice(0, 110) + '…';
          return '<div style="color:' + color + '">' +
                 diagEscape(text) + '</div>';
        });
        diagDiv.innerHTML = lines.length ? lines.join('')
          : '<div style="color:#ffffff">诊断日志已开启，等待事件…</div>';
      };
      window.__rmSetDiag = function(on) {
        diagOn = !!on;
        if (diagOn) {
          if (__rmHasNativeOverlay()) {
            __rmDiagLog('diagnostics overlay on');
            __rmPostDiagLines();
            return 'diag on';
          }
          if (!diagDiv || !diagDiv.parentNode) {
            diagDiv = document.createElement('div');
            diagDiv.style.cssText = 'position:fixed;' +
              'left:calc(env(safe-area-inset-left, 0px) + 8px);' +
              'top:50%;transform:translateY(-50%);' +
              'min-width:180px;min-height:24px;' +
              'max-width:62vw;z-index:2147483646 !important;' +
              'pointer-events:none;' +
              'font:10px/1.45 monospace;background:rgba(0,0,0,0.65);' +
              'padding:4px 7px;border-radius:5px;word-break:break-all;';
            document.documentElement.appendChild(diagDiv);
          }
          diagDiv.style.display = 'block';
          __rmDiagLog('diagnostics overlay on');
          window.__rmRenderDiag();
          return 'diag on';
        }
        __rmPostOverlay({ type: 'diag', on: false, lines: [] });
        if (diagDiv) {
          diagDiv.style.display = 'none';
          __rmDiagLog('diagnostics overlay off');
          return 'diag off';
        }
        __rmDiagLog('diagnostics overlay off');
        return 'diag off';
      };
      if (__rmDiagDefault) {
        if (document.body) { window.__rmSetDiag(true); }
        else {
          document.addEventListener('DOMContentLoaded', function() {
            window.__rmSetDiag(true);
          });
        }
      }
      // Fallback-div keeper: if a game/plugin wipes or
      // covers documentElement children, re-attach the
      // fallback divs on top. Native overlays need none
      // of this; this only runs when divs exist.
      setInterval(function() {
        try {
          [fpsDiv, diagDiv].forEach(function(div) {
            if (div && div.style.display !== 'none' &&
                div.parentNode !== document.documentElement) {
              document.documentElement.appendChild(div);
            }
          });
        } catch (e) {}
      }, 1000);
      window.__rmBootstrapOK = true;
      if (window.__rmDiag) window.__rmDiag('bootstrap ok');
    } catch (e) {
      window.__rmBootstrapInstalled = false;
      window.__rmBootstrapError = String((e && e.stack) || e);
      if (window.__rmDiag) {
        window.__rmDiag('bootstrap FAIL ' + window.__rmBootstrapError,
          'error');
      }
      if (window.console && console.error) {
        console.error('bootstrap FAIL', e);
      }
    }
    })();
    """#
    }

    private func startGame(root: URL) {
        saveStore = SaveStore(
            identitySeed: GameStore.shared.identitySeed ??
                (root.deletingLastPathComponent().lastPathComponent +
                 "|" + root.lastPathComponent))
        schemeHandler.rootURL = root
        nativeAudio.stopAll(why: "game start/switch")
        nativeAudio.rootURL = root
        schemeHandler.disableCheatMenu = disableCheatMenuEnabled
        currentGameRoot = root
        isGameRunning = true
        pageLoaded = true
        showGame()
        updateNativeOverlayVisibility()
        applyKeepAwake()
        refreshUserScripts()
        // Restored games may never have persisted the img count
        // (key added after the folder was picked): bootstrap
        // then ran with imgFiles=0 and the memory cap stayed
        // loose (device v1.13). Count capped in background,
        // persist, and push the real number into the live page.
        let knownImg = lastCandidate?.subdirCounts["img"]
            ?? UserDefaults.standard.integer(
                forKey: "lastImageFileCount")
        if knownImg <= 0 {
            let imgDir = root.appendingPathComponent("img")
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let count = GameStore.shared.countFiles(
                    in: imgDir, cap: 20000)
                DispatchQueue.main.async {
                    guard let self = self, count > 0 else { return }
                    UserDefaults.standard.set(
                        count, forKey: "lastImageFileCount")
                    self.recordNativeDiagnostic(
                        "img file count learned: \(count)")
                    self.webView?.evaluateJavaScript(
                        "window.__rmSetImageFileCount && " +
                        "window.__rmSetImageFileCount(\(count));",
                        completionHandler: nil)
                }
            }
        }
        // Same rmgame:// origin for every game: bypass the HTTP cache
        // so a previously played game's files never shadow this one's.
        // (Saves live in localStorage, untouched by cache policy.)
        webView.load(URLRequest(url: GameSchemeHandler.startURL,
                                cachePolicy: .reloadIgnoringLocalCacheData))
    }

    // MARK: - Import / diagnostics UI

    /// Relaunch restore bypasses folder discovery, so the
    /// persisted diagnostics header can carry an outdated
    /// engine judgement forever (device 2026-12-30: MZ game
    /// with js/rmmz_scenes.js present still showed unknown in
    /// v1.20 because the header was written when first picked
    /// under an older shell). Re-detect engine + scripts from
    /// the restored root (cheap: one js/ listing) and patch
    /// those two header lines in place.
    private func refreshRestoredDiagnostics(root: URL) {
        let store = GameStore.shared
        let scripts = store.referencedScripts(
            in: root.appendingPathComponent("index.html"))
        let engine = store.detectEngine(root: root, scripts: scripts)
        let defaults = UserDefaults.standard
        guard let saved = defaults.string(
            forKey: "lastDiagnosticsText") else { return }
        let scriptLine = "index.html 引用脚本：" +
            (scripts.isEmpty ? "无" : scripts.joined(separator: ", "))
        let lines = saved.components(separatedBy: "\n").map { line -> String in
            if line.hasPrefix("引擎判断：") {
                return "引擎判断：" + engine
            }
            if line.hasPrefix("index.html 引用脚本：") {
                return scriptLine
            }
            return line
        }
        defaults.set(lines.joined(separator: "\n"),
                     forKey: "lastDiagnosticsText")
    }

    private func showImport(message: String?) {
        showHome()
        homeController.setLibraryStatus(message)
    }

    // MARK: - Home UI (v1.26 游戏库 / 设置）

    private func buildHome() {
        homeController = HomeViewController()
        homeController.host = self
        addChild(homeController)
        homeController.view.frame = view.bounds
        homeController.view.autoresizingMask =
            [.flexibleWidth, .flexibleHeight]
        view.addSubview(homeController.view)
        homeController.didMove(toParent: self)
    }

    func showHome() {
        homeVisible = true
        homeController.view.isHidden = false
        view.bringSubviewToFront(homeController.view)
        menuButton.isHidden = true
        virtualKeysView.isHidden = true
        updateNativeOverlayVisibility()
        applyKeepAwake()
        setNeedsStatusBarAppearanceUpdate()
        if #available(iOS 16.0, *) {
            setNeedsUpdateOfSupportedInterfaceOrientations()
        } else {
            UIViewController
                .attemptRotationToDeviceOrientation()
        }
        homeController.refresh()
    }

    func showGame() {
        homeVisible = false
        homeController.view.isHidden = true
        webView.isHidden = false
        menuButton.isHidden = false
        layoutMenuButton()
        lastSentViewport = .zero
        sendNativeViewportSize()
        virtualKeysView.isHidden = !virtualKeysEnabled
        view.bringSubviewToFront(virtualKeysView)
        view.bringSubviewToFront(menuButton)
        updateNativeOverlayVisibility()
        applyKeepAwake()
        setNeedsStatusBarAppearanceUpdate()
        if #available(iOS 16.0, *) {
            setNeedsUpdateOfSupportedInterfaceOrientations()
            if let scene = view.window?.windowScene {
                scene.requestGeometryUpdate(
                    .iOS(interfaceOrientations: .landscape)) {
                    _ in }
            }
        } else {
            UIViewController
                .attemptRotationToDeviceOrientation()
        }
    }

    /// 游戏库 tab "继续游戏": start the selected game, or
    /// just reveal it if the page is already running.
    func continueGame() {
        if isGameRunning && pageLoaded {
            showGame()
            // Re-assert display scaling after the home
            // detour (window size may have changed).
            webView.evaluateJavaScript(
                "window.__rmApplyDisplayScale && " +
                "window.__rmApplyDisplayScale('return-home');",
                completionHandler: nil)
            return
        }
        guard let root = currentGameRoot else {
            pickFolder()
            return
        }
        startGame(root: root)
    }

    func pickFolderFromHome() { pickFolder() }

    func selectRecentGame(at index: Int) {
        guard let root = GameStore.shared
            .activateRecentGame(at: index),
              FileManager.default.fileExists(
                atPath: root.appendingPathComponent(
                    "index.html").path) else {
            simpleAlert(
                title: "打不开这个游戏",
                message: "文件夹可能已被移动或删除，" +
                    "请重新选择游戏文件夹。")
            homeController.refresh()
            return
        }
        // Switching games: flush the old game's saves,
        // drop its candidate/diagnostics, load the new one.
        webView.evaluateJavaScript(
            "window.__rmSaveFlush && window.__rmSaveFlush();",
            completionHandler: nil)
        saveStore?.flush()
        lastCandidate = nil
        lastPickedFolder = GameStore.shared.pickedFolderURL
        refreshRestoredDiagnostics(root: root)
        recordNativeDiagnostic(
            "recent game selected index=\(index) " +
            "name=\(GameStore.shared.savedDisplayName ?? "?")")
        startGame(root: root)
    }

    func showHomeDiagnostics() {
        if let candidate = lastCandidate,
           let picked = lastPickedFolder {
            showDiagnostics(candidate: candidate,
                            picked: picked, canStart: false)
        } else {
            let saved = UserDefaults.standard.string(
                forKey: "lastDiagnosticsText")
            var message = saved ?? "还没有导入过游戏。"
            if let cover = GameStore.shared
                .lastCoverDiagnostic {
                message += "\n封面：\(cover)"
            }
            simpleAlert(title: "诊断信息", message: message)
        }
    }

    // Settings applied live from the 设置 tab. Anything
    // needing a reload (画质 / 禁用作弊菜单） goes through
    // its confirm flow so it never silently does nothing.
    func applyFpsSetting() {
        updateNativeOverlayVisibility()
        refreshStatsLabel()
        if pageLoaded {
            setOverlay(function: "__rmSetFps", on: fpsEnabled)
        }
    }

    func applyDiagSetting() {
        updateNativeOverlayVisibility()
        if pageLoaded {
            setOverlay(function: "__rmSetDiag", on: diagEnabled)
        }
    }

    func applyVirtualKeysSetting() {
        virtualKeysView.applyLayout(
            VirtualKeyLayout.load())
        virtualKeysView.isHidden =
            homeVisible || !virtualKeysEnabled
        updateNativeOverlayVisibility()
    }

    func applyDisplayScaleSetting() {
        recordNativeDiagnostic(
            "display scale mode -> \(displayScaleMode) " +
            "(\(displayScaleModeName))")
        if pageLoaded {
            webView.evaluateJavaScript(
                "window.__rmSetDisplayScaleMode && " +
                "window.__rmSetDisplayScaleMode(" +
                "\(displayScaleMode));",
                completionHandler: nil)
        }
    }

    func chooseResolutionMode(_ mode: Int) {
        guard mode != resolutionMode else { return }
        if isGameRunning && pageLoaded {
            confirmResolutionMode(mode)
        } else {
            resolutionMode = mode
            recordNativeDiagnostic(
                "resolution mode -> \(mode) (applies on " +
                "next game start)")
            homeController.refresh()
        }
    }

    func toggleDisableCheatMenuFromSettings() {
        if isGameRunning && pageLoaded {
            confirmToggleDisableCheatMenu()
        } else {
            disableCheatMenuEnabled.toggle()
            schemeHandler.disableCheatMenu =
                disableCheatMenuEnabled
            homeController.refresh()
        }
    }

    func openCheatMenuFromSettings() {
        guard isGameRunning && pageLoaded else {
            simpleAlert(
                title: "作弊菜单",
                message: "先在「游戏库」里开始游戏，" +
                    "作弊菜单在游戏内打开。")
            return
        }
        showGame()
        webView.evaluateJavaScript(
            "window.__rmOpenCheatMenu && " +
            "window.__rmOpenCheatMenu();",
            completionHandler: nil)
    }

    func copyLogFromSettings(compact: Bool) {
        guard pageLoaded else {
            simpleAlert(
                title: "还没有日志",
                message: "先开始一次游戏，日志会在" +
                    "游戏运行后生成。")
            return
        }
        copyDiagnosticsLog(compact: compact)
    }

    func releaseMemoryFromSettings() {
        guard pageLoaded else {
            simpleAlert(
                title: "游戏未运行",
                message: "开始游戏后才能释放游戏缓存。")
            return
        }
        releaseMemoryManually()
    }

    func clearSavesFromSettings() {
        confirmClearSaves()
    }

    @objc private func pickFolder() {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.folder], asCopy: false)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    /// Discovery progress (v2.4): the "正在自动查找…"
    /// status used to linger forever after a successful
    /// find (nothing cleared it). Now it clears when the
    /// search ends, and a long search says so instead of
    /// looking stuck.
    private var discoveryToken = 0

    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        guard let picked = urls.first else { return }
        lastPickedFolder = picked
        GameStore.shared.beginAccessing(picked)
        showImport(message: "正在自动查找游戏根目录…")
        homeController.setLibraryBusy(true)
        discoveryToken += 1
        let token = discoveryToken
        let started = Date()
        for hintAt in [8.0, 25.0] {
            DispatchQueue.main.asyncAfter(
                deadline: .now() + hintAt) { [weak self] in
                guard let self = self,
                      self.discoveryToken == token else {
                    return
                }
                let secs = Int(Date()
                    .timeIntervalSince(started))
                self.homeController.setLibraryStatus(
                    "还在查找游戏根目录…（已 \(secs) 秒，"
                    + "文件很多或 iCloud 未下载完时会慢一些）")
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let candidates = GameStore.shared.discoverCandidates(in: picked)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.discoveryToken += 1
                self.homeController.setLibraryBusy(false)
                self.homeController.setLibraryStatus(nil)
                self.handle(candidates: candidates, picked: picked)
            }
        }
    }

    private func handle(candidates: [GameCandidate], picked: URL) {
        if candidates.isEmpty {
            showDiagnosticsNotFound(picked: picked)
        } else if candidates.count == 1 {
            confirm(candidate: candidates[0], picked: picked)
        } else {
            // Multiple plausible roots: let the user tap one.
            let alert = UIAlertController(
                title: "找到多个游戏目录",
                message: "点选要玩的那个：",
                preferredStyle: .alert)
            for candidate in candidates.prefix(8) {
                let label = candidate.relativePath.isEmpty
                    ? "（所选文件夹本身）"
                    : candidate.relativePath
                alert.addAction(UIAlertAction(
                    title: "\(label)  ·  \(candidate.engine)",
                    style: .default) { [weak self] _ in
                    self?.confirm(candidate: candidate, picked: picked)
                })
            }
            alert.addAction(UIAlertAction(title: "取消", style: .cancel))
            present(alert, animated: true)
        }
    }

    private func confirm(candidate: GameCandidate, picked: URL) {
        homeController.setLibraryStatus(nil)
        homeController.setLibraryBusy(false)
        lastCandidate = candidate
        GameStore.shared.save(pickedFolder: picked,
                              gameRootRelativePath: candidate.relativePath,
                              engine: candidate.engine)
        UserDefaults.standard.set(
            diagnosticsText(candidate: candidate, picked: picked),
            forKey: "lastDiagnosticsText")
        UserDefaults.standard.set(candidate.subdirCounts["img"] ?? -1,
                                  forKey: "lastImageFileCount")
        showDiagnostics(candidate: candidate, picked: picked, canStart: true)
    }

    private func diagnosticsText(candidate: GameCandidate, picked: URL) -> String {
        var lines: [String] = []
        lines.append("所选文件夹：\(picked.lastPathComponent)")
        lines.append("游戏根目录：\(candidate.relativePath.isEmpty ? "（所选文件夹本身）" : candidate.relativePath)")
        lines.append("引擎判断：\(candidate.engine)")
        lines.append("index.html 引用脚本：\(candidate.coreScripts.isEmpty ? "无" : candidate.coreScripts.joined(separator: ", "))")
        for name in ["js", "data", "img", "audio", "movies"] {
            let count = candidate.subdirCounts[name] ?? -1
            lines.append("\(name)/：\(count < 0 ? "不存在" : "\(count) 个文件\(count >= 20000 ? "（已达统计上限）" : "")")")
        }
        if (candidate.subdirCounts["img"] ?? -1) >= 10000 {
            lines.append("提示：图片文件很多（动态场景序列图），内存压力大；建议在主界面「设置」开启低清模式。壳已自动压低贴图缓存上限。")
        }
        if (candidate.subdirCounts["movies"] ?? -1) > 0 {
            lines.append("提示：movies 里的 webm 在 iOS 上可能播不了，mp4(H.264) 才稳。")
        }
        return lines.joined(separator: "\n")
    }

    private func showDiagnostics(candidate: GameCandidate, picked: URL, canStart: Bool) {
        let alert = UIAlertController(
            title: "已找到游戏目录",
            message: diagnosticsText(candidate: candidate, picked: picked),
            preferredStyle: .alert)
        if canStart {
            alert.addAction(UIAlertAction(title: "开始游戏", style: .default) { [weak self] _ in
                self?.startGame(root: candidate.rootURL)
            })
        }
        alert.addAction(UIAlertAction(title: "重新选择文件夹", style: .default) { [weak self] _ in
            self?.pickFolder()
        })
        alert.addAction(UIAlertAction(title: "关闭", style: .cancel))
        present(alert, animated: true)
    }

    private func showDiagnosticsNotFound(picked: URL) {
        homeController.setLibraryBusy(true)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let listing = GameStore.shared.firstLevelListing(of: picked)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.homeController.setLibraryBusy(false)
                var lines = ["在「\(picked.lastPathComponent)」里没找到含 index.html 且带 js/data/img 的目录。",
                             "可能原因：文件还没从 iCloud 下载完，或选错了文件夹。",
                             "", "一级目录清单："]
                for entry in listing.prefix(40) {
                    if entry.isDirectory {
                        lines.append("📁 \(entry.name)/（\(entry.itemCount) 项）")
                    } else {
                        lines.append("📄 \(entry.name)（\(GameStore.humanSize(entry.sizeBytes))）")
                    }
                }
                if listing.count > 40 { lines.append("…还有 \(listing.count - 40) 项") }
                let alert = UIAlertController(
                    title: "没找到游戏目录",
                    message: lines.joined(separator: "\n"),
                    preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "重新选择文件夹", style: .default) { [weak self] _ in
                    self?.pickFolder()
                })
                alert.addAction(UIAlertAction(title: "关闭", style: .cancel))
                self.present(alert, animated: true)
                self.showImport(message: "没找到游戏目录，详情见弹窗（可截图）。")
            }
        }
    }


    // MARK: - Native overlays (FPS/memory + diagnostics)

    /// Native overlays above the WKWebView (v1.25). The JS
    /// div versions kept getting covered by the game
    /// canvas after restarts; these cannot be covered by
    /// page content, and visibility follows the persisted
    /// toggles only, so reloads restore them as-is.
    private func buildNativeOverlays() {
        statsLabel = UILabel()
        statsLabel.font = .monospacedSystemFont(ofSize: 12,
                                                weight: .semibold)
        statsLabel.textColor = UIColor(red: 0.49, green: 0.99,
                                       blue: 0, alpha: 1)
        statsLabel.backgroundColor = UIColor(white: 0, alpha: 0.65)
        statsLabel.layer.cornerRadius = 4
        statsLabel.layer.masksToBounds = true
        statsLabel.textAlignment = .center
        statsLabel.text = "-- FPS"
        // Tap the stats label to toggle the diagnostics
        // overlay without opening the menu.
        statsLabel.isUserInteractionEnabled = true
        statsLabel.addGestureRecognizer(
            UITapGestureRecognizer(
                target: self,
                action: #selector(toggleDiagFromStats)))
        view.addSubview(statsLabel)

        diagTextView = UITextView()
        diagTextView.isEditable = false
        diagTextView.isSelectable = false
        diagTextView.isScrollEnabled = false
        // Touch-through: never eat game touches.
        diagTextView.isUserInteractionEnabled = false
        diagTextView.backgroundColor = UIColor(white: 0,
                                               alpha: 0.65)
        diagTextView.layer.cornerRadius = 5
        diagTextView.textContainerInset =
            UIEdgeInsets(top: 4, left: 7, bottom: 4, right: 7)
        diagTextView.text = "诊断日志已开启，等待事件…"
        diagTextView.font = .monospacedSystemFont(ofSize: 10,
                                                  weight: .regular)
        diagTextView.textColor = .white
        view.addSubview(diagTextView)

        // 1s refresh: footprint + stale-FPS detection.
        // JS stats arrive on the same cadence.
        statsTimer = Timer.scheduledTimer(
            withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshStatsLabel()
        }
        updateNativeOverlayVisibility()
        refreshStatsLabel()
    }

    @objc private func toggleDiagFromStats() {
        diagEnabled.toggle()
        updateNativeOverlayVisibility()
        setOverlay(function: "__rmSetDiag", on: diagEnabled)
    }

    func updateNativeOverlayVisibility() {
        guard statsLabel != nil, diagTextView != nil else { return }
        statsLabel.isHidden = !(isGameRunning && fpsEnabled)
        diagTextView.isHidden = !(isGameRunning && diagEnabled)
        // Always on top of web view + virtual keys; the
        // menu button stays above everything.
        view.bringSubviewToFront(diagTextView)
        view.bringSubviewToFront(statsLabel)
        if menuButton != nil { view.bringSubviewToFront(menuButton) }
        view.setNeedsLayout()
    }

    private func layoutNativeOverlays() {
        guard statsLabel != nil, diagTextView != nil else { return }
        let safe = view.safeAreaInsets
        // Top-left, clear of the notch/Dynamic Island via
        // the safe area (landscape: island on one side).
        let statsWidth: CGFloat = 230
        statsLabel.frame = CGRect(
            x: safe.left + 8, y: safe.top + 6,
            width: statsWidth, height: 20)
        let diagWidth = min(view.bounds.width * 0.62, 560)
        let diagHeight: CGFloat = 190
        diagTextView.frame = CGRect(
            x: safe.left + 8,
            y: max(safe.top + 32,
                   (view.bounds.height - diagHeight) / 2),
            width: diagWidth, height: diagHeight)
    }

    /// Shell-process physical footprint in MB. The
    /// WebContent process is separate and not measurable
    /// from here; the label says 壳 for this number and
    /// marks the JS cache figure as an estimate.
    private func shellFootprintMB() -> Double? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size /
            MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(
                to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_,
                          task_flavor_t(TASK_VM_INFO),
                          intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Double(info.phys_footprint) / 1_048_576
    }

    private func memorySummaryText() -> String {
        var parts: [String] = []
        if let shell = shellFootprintMB() {
            parts.append("壳\(Int(shell.rounded()))MB")
        }
        if let cache = lastJSCacheMB {
            parts.append("缓存~\(Int(cache.rounded()))MB")
        }
        return parts.joined(separator: "·")
    }

    func refreshStatsLabel() {
        guard statsLabel != nil, !statsLabel.isHidden else { return }
        let fresh = lastJSFpsAt.map {
            Date().timeIntervalSince($0) < 3
        } ?? false
        let fpsText = (fresh && lastJSFps != nil)
            ? "\(lastJSFps!) FPS" : "-- FPS"
        let mem = memorySummaryText()
        statsLabel.text = mem.isEmpty ? fpsText
                                      : fpsText + " " + mem
    }

    func applyKeepAwake() {
        UIApplication.shared.isIdleTimerDisabled =
            keepAwakeEnabled && isGameRunning
    }

    // MARK: - Floating menu

    private func buildMenuButton() {
        menuButton = UIButton(type: .system)
        menuButton.setTitle("☰", for: .normal)
        menuButton.titleLabel?.font = .systemFont(ofSize: 17)
        menuButton.setTitleColor(.white, for: .normal)
        menuButton.backgroundColor = UIColor(white: 0, alpha: 0.35)
        menuButton.layer.cornerRadius = 18
        menuButton.frame = CGRect(x: 0, y: 0, width: 36, height: 36)
        menuButton.addTarget(self, action: #selector(showMenu), for: .touchUpInside)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(dragMenu(_:)))
        menuButton.addGestureRecognizer(pan)
        view.addSubview(menuButton)
    }

    /// Menu button position (v2.1): relative centre
    /// (0-1) persisted across launches; nil = anchored
    /// to the top-right safe area. v2.0 positioned it
    /// once at first layout -- which happens in
    /// portrait on the home UI -- and never again, so
    /// after rotating to landscape it sat mid-screen
    /// (Leslie device screenshot 2026-12-31).
    private var menuButtonRel: CGPoint? {
        get {
            let d = UserDefaults.standard
            guard let x = d.object(forKey: "menuBtnRelX")
                    as? Double,
                  let y = d.object(forKey: "menuBtnRelY")
                    as? Double else { return nil }
            return CGPoint(x: x, y: y)
        }
        set {
            let d = UserDefaults.standard
            if let v = newValue {
                d.set(Double(v.x), forKey: "menuBtnRelX")
                d.set(Double(v.y), forKey: "menuBtnRelY")
            } else {
                d.removeObject(forKey: "menuBtnRelX")
                d.removeObject(forKey: "menuBtnRelY")
            }
        }
    }

    /// Pure clamp: centre kept inside bounds minus
    /// safe-area insets and half the button. Mirrored
    /// in Tests/test_logic.py.
    static func clampMenuCenter(_ c: CGPoint,
                                bounds: CGRect,
                                safe: UIEdgeInsets)
        -> CGPoint {
        let half: CGFloat = 18
        let minX = safe.left + half
        let maxX = max(minX, bounds.width - safe.right - half)
        let minY = safe.top + half
        let maxY = max(minY,
                       bounds.height - safe.bottom - half)
        return CGPoint(x: min(max(c.x, minX), maxX),
                       y: min(max(c.y, minY), maxY))
    }

    func layoutMenuButton() {
        guard menuButton != nil, view.bounds.width > 0,
              view.bounds.height > 0 else { return }
        let safe = view.safeAreaInsets
        let desired: CGPoint
        if let rel = menuButtonRel {
            desired = CGPoint(
                x: rel.x * view.bounds.width,
                y: rel.y * view.bounds.height)
        } else {
            desired = CGPoint(
                x: view.bounds.width - safe.right - 30,
                y: safe.top + 30)
        }
        menuButton.center = Self.clampMenuCenter(
            desired, bounds: view.bounds, safe: safe)
    }

    func resetMenuButtonPosition() {
        menuButtonRel = nil
        layoutMenuButton()
        recordNativeDiagnostic(
            "menu button position reset to top-right")
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutNativeOverlays()
        layoutMenuButton()
        sendNativeViewportSize()
    }

    /// Tell the page the real web-view size in CSS px.
    /// Under LiveContainer window.innerWidth can report
    /// a smaller guest viewport than the visible area
    /// (canvas stuck in the top-left, v2.0 screenshot),
    /// so the display scaler trusts this native size
    /// over JS-reported ones.
    private var lastSentViewport: CGSize = .zero
    private func sendNativeViewportSize() {
        guard webView != nil, pageLoaded else { return }
        let size = webView.bounds.size
        guard size.width > 0, size.height > 0,
              abs(size.width - lastSentViewport.width) > 1 ||
              abs(size.height - lastSentViewport.height) > 1
        else { return }
        lastSentViewport = size
        webView.evaluateJavaScript(
            "window.__rmSetNativeViewport && " +
            "window.__rmSetNativeViewport(" +
            "\(Int(size.width.rounded()))," +
            "\(Int(size.height.rounded())));",
            completionHandler: nil)
    }

    @objc private func dragMenu(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: view)
        menuButton.center = Self.clampMenuCenter(
            CGPoint(x: menuButton.center.x + translation.x,
                    y: menuButton.center.y + translation.y),
            bounds: view.bounds, safe: view.safeAreaInsets)
        gesture.setTranslation(.zero, in: view)
        if gesture.state == .ended ||
            gesture.state == .cancelled {
            menuButtonRel = CGPoint(
                x: menuButton.center.x / view.bounds.width,
                y: menuButton.center.y / view.bounds.height)
        }
    }

    /// In-game menu (v1.26): only essentials. All
    /// settings moved to the home 设置 tab.
    @objc private func showMenu() {
        let alert = UIAlertController(
            title: appVersionText,
            message: "画质：\(resolutionModeName) · " +
                "缩放：\(displayScaleModeName) · " +
                "虚拟按键：\(virtualKeysEnabled ? "开" : "关")",
            preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(
            title: "返回主界面", style: .default) {
            [weak self] _ in self?.showHome()
        })
        alert.addAction(UIAlertAction(
            title: "恢复声音", style: .default) {
            [weak self] _ in
            self?.scheduleAudioRecovery(reason: "manual-menu")
        })
        alert.addAction(UIAlertAction(
            title: (nativeAudio.isActive ? "✓ " : "　") +
                "原生音频兜底",
            style: .default) { [weak self] _ in
            guard let self = self else { return }
            if self.nativeAudio.isActive {
                self.nativeAudio.stopAll(
                    why: "manual menu off")
                self.webView.evaluateJavaScript(
                    "window.__rmSetNativeAudioActive && " +
                    "window.__rmSetNativeAudioActive(" +
                    "false, 'manual menu off');",
                    completionHandler: nil)
            } else {
                self.webView.evaluateJavaScript(
                    "window.__rmStartNativeAudio ? " +
                    "window.__rmStartNativeAudio(" +
                    "'manual-menu') : 'missing';"
                ) { [weak self] result, _ in
                    self?.recordNativeDiagnostic(
                        "manual native audio start result=" +
                        "\(String(describing: result))")
                }
            }
        })
        alert.addAction(UIAlertAction(
            title: "重载游戏…", style: .default) {
            [weak self] _ in self?.confirmReloadGame()
        })
        alert.addAction(UIAlertAction(
            title: "复制精简日志", style: .default) {
            [weak self] _ in
            self?.copyDiagnosticsLog(compact: true)
        })
        alert.addAction(UIAlertAction(
            title: (virtualKeysEnabled ? "✓ " : "　") +
                "虚拟按键",
            style: .default) { [weak self] _ in
            guard let self = self else { return }
            self.virtualKeysEnabled.toggle()
            self.applyVirtualKeysSetting()
        })
        alert.addAction(UIAlertAction(
            title: "立即释放内存", style: .default) {
            [weak self] _ in self?.releaseMemoryManually()
        })
        alert.addAction(UIAlertAction(title: "继续游戏",
                                      style: .cancel))
        if let popover = alert.popoverPresentationController {
            popover.sourceView = menuButton
            popover.sourceRect = menuButton.bounds
        }
        present(alert, animated: true)
    }

    /// Manual pressure relief: same gentle cleanup as the
    /// memory-warning path (truncate to cap + texture GC
    /// + static audio buffers), on demand before a heavy
    /// scene. In-use textures are untouched.
    func releaseMemoryManually() {
        let js = "(window.__rmClearImageCaches ? " +
            "window.__rmClearImageCaches('manual') : 'missing');" +
            "(window.__rmClearAudioCaches ? " +
            "window.__rmClearAudioCaches('manual') : '');"
        webView.evaluateJavaScript(js) { [weak self] result, error in
            guard let self = self else { return }
            self.recordNativeDiagnostic(
                "manual memory release result=" +
                "\(String(describing: result)) error=" +
                "\(String(describing: error))")
            self.refreshStatsLabel()
            self.simpleAlert(
                title: "已释放内存",
                message: "图片缓存已截断到上限、纹理 GC 已跑、" +
                    "静态音频缓冲已清。当前\(self.memorySummaryText())" +
                    "（缓存为估算）。")
        }
    }

    /// FPS/diagnostics overlay toggle with receipt. Device report
    /// 2026-12-30: turning either on showed nothing, and the old
    /// `window.__rmSetFps && ...` call failed silently if the
    /// function was missing in the live page. Now: log the JS
    /// ack/error natively, and if the setter is missing, evaluate
    /// the (idempotent) bootstrap into the live page and retry.
    func setOverlay(function: String, on: Bool) {
        let js = "(window.\(function) ? window.\(function)(\(on)) " +
                 ": 'missing \(function)');"
        webView.evaluateJavaScript(js) { [weak self] result, error in
            guard let self = self else { return }
            if let error = error {
                self.recordNativeDiagnostic(
                    "overlay \(function) on=\(on) ERROR " +
                    "\(error.localizedDescription)")
                return
            }
            self.recordNativeDiagnostic(
                "overlay \(function) on=\(on) " +
                "result=\(String(describing: result))")
            if String(describing: result).contains("missing") {
                let bootstrap = Self.bootstrapJS(
                    fps: self.fpsEnabled,
                    resolutionMode: self.resolutionMode,
                    displayScaleMode: self.displayScaleMode,
                    diag: self.diagEnabled,
                    physicalMemoryMB: Int(
                        ProcessInfo.processInfo.physicalMemory
                        / 1_048_576),
                    imageFileCount: self.lastCandidate?
                        .subdirCounts["img"]
                        ?? UserDefaults.standard.integer(
                            forKey: "lastImageFileCount"),
                    previousTermination: self.previousTerminationReason)
                self.webView.evaluateJavaScript(bootstrap + "\n" + js) {
                    [weak self] result2, error2 in
                    self?.recordNativeDiagnostic(
                        "overlay \(function) retry on=\(on) " +
                        "result=\(String(describing: result2)) " +
                        "error=\(String(describing: error2))")
                }
            }
        }
    }

    /// Resolution tiers clamp devicePixelRatio / canvas
    /// backing at document start, so switching only takes
    /// effect after a reload. Warn about unsaved progress,
    /// then reload immediately (chosen over a passive
    /// hint so the setting never looks broken).
    func confirmResolutionMode(_ mode: Int) {
        guard mode != resolutionMode else { return }
        let names = ["原画", "低清 960×540", "超低清 640×360"]
        let detail: String
        switch mode {
        case 1:
            detail = "渲染分辨率限制为 1 倍、画布封顶 " +
                "960×540，动态场景更稳，画面略糊。"
        case 2:
            detail = "画布封顶 640×360，图片缓存与纹理" +
                "回收更激进，爆内存时最稳，但文字和 CG " +
                "会明显变糊。"
        default:
            detail = "恢复原始渲染分辨率，画面最清晰，" +
                "图片很多的游戏更容易爆内存。"
        }
        let alert = UIAlertController(
            title: "切换到\(names[mode])？",
            message: detail +
                "切换需要重新加载游戏，未存档的进度会丢失。",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消",
                                      style: .cancel))
        alert.addAction(UIAlertAction(
            title: "重新加载", style: .default) { [weak self] _ in
            guard let self = self else { return }
            // Flush saves first, then load the start URL
            // cache-bypassing instead of a bare reload()
            // (device report 2026-12-30). Folder choice
            // and saves live outside the page and survive.
            self.recordNativeDiagnostic(
                "resolution mode -> \(mode), reloading")
            self.webView.evaluateJavaScript(
                "window.__rmDiag && window.__rmDiag(" +
                "'resolution mode -> \(mode), reloading', " +
                "'warn');" +
                "window.__rmSaveFlush && window.__rmSaveFlush();",
                completionHandler: nil)
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.3) { [weak self] in
                guard let self = self else { return }
                self.resolutionMode = mode
                self.saveStore?.flush()
                self.refreshUserScripts()
                self.updateNativeOverlayVisibility()
                self.webView.load(URLRequest(
                    url: GameSchemeHandler.startURL,
                    cachePolicy: .reloadIgnoringLocalCacheData))
            }
        })
        present(alert, animated: true)
    }

    /// Porter cheat-menu stripping happens while serving
    /// index.html, so toggling only takes effect after a reload.
    /// Default on; turning it off restores the game's own cheat
    /// menu for comparison. Game files are never modified.
    func confirmToggleDisableCheatMenu() {
        let turningOn = !disableCheatMenuEnabled
        let alert = UIAlertController(
            title: turningOn ? "开启「禁用游戏作弊菜单」？"
                             : "关闭「禁用游戏作弊菜单」？",
            message: turningOn
                ? "重新加载后，游戏自带（搬运人添加）的作弊脚本会被剥掉不再运行，改用小壳菜单里的「作弊菜单」。未存档的进度会丢失。"
                : "重新加载后恢复游戏自带的作弊菜单（可能带回串场/回想崩溃问题），仅供对比。未存档的进度会丢失。",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "重新加载", style: .default) { [weak self] _ in
            guard let self = self else { return }
            self.disableCheatMenuEnabled = turningOn
            self.schemeHandler.disableCheatMenu = turningOn
            self.webView.evaluateJavaScript(
                "window.__rmSaveFlush && window.__rmSaveFlush();",
                completionHandler: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.saveStore?.flush()
                self?.webView.reload()
            }
        })
        present(alert, animated: true)
    }

    /// Last resort when an AudioContext is closed (cannot be
    /// revived in place): reload the page. Saves live in the
    /// native save bridge / localStorage and survive; only
    /// unsaved in-game progress is lost.
    private func confirmReloadGame() {
        let alert = UIAlertController(
            title: "重载游戏？",
            message: "重新加载游戏页面，存档保留，未存档的进度会丢失。声音彻底恢复不了时再用。",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "重载", style: .default) { [weak self] _ in
            guard let self = self else { return }
            self.webView.evaluateJavaScript(
                "window.__rmSaveFlush && window.__rmSaveFlush();",
                completionHandler: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.saveStore?.flush()
                self?.webView.reload()
            }
        })
        present(alert, animated: true)
    }

    func confirmClearSaves() {
        let alert = UIAlertController(
            title: "清除存档数据？",
            message: "会删掉这个壳里所有游戏的存档（原生大容量存档 + localStorage / IndexedDB），无法恢复。游戏文件本身不受影响。",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "清除", style: .destructive) { [weak self] _ in
            guard let self = self else { return }
            self.saveStore?.clearAll()
            SaveStore.clearAllStores()
            // Rebuild preload scripts from the now-empty store so the
            // reload cannot resurrect cleared saves.
            if let root = self.schemeHandler.rootURL {
                self.saveStore = SaveStore(
                    identitySeed: GameStore.shared.identitySeed ??
                (root.deletingLastPathComponent().lastPathComponent +
                 "|" + root.lastPathComponent))
            }
            self.refreshUserScripts()
            WKWebsiteDataStore.default().removeData(
                ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                modifiedSince: .distantPast) {
                self.webView.reload()
            }
        })
        present(alert, animated: true)
    }

    /// Asks JS for the full log text; the reply arrives via the
    /// rmCopyLog message handler, which prepends shell/game info and
    /// puts it on the native pasteboard.
    func copyDiagnosticsLog(compact: Bool) {
        let exporter = compact ? "__rmDiagExportCompact"
                               : "__rmDiagExport"
        let js = "window.webkit && " +
            "window.webkit.messageHandlers.rmCopyLog.postMessage({" +
            "mode: '\(compact ? "compact" : "full")', " +
            "log: (window.\(exporter) ? window.\(exporter)() : ''), " +
            "memory: (window.__rmMemorySnapshot ? " +
            "window.__rmMemorySnapshot() : '')});"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        applyKeepAwake()
        updateNativeOverlayVisibility()
        scheduleAudioRecovery(reason: "native-viewWillAppear")
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        scheduleAudioRecovery(reason: "native-viewDidAppear")
    }

    /// Full foreground audio recovery: re-activate the native
    /// session, then ask JS to resume WebAudio contexts + replay
    /// BGM/BGS, logging the trigger reason into the diagnostics
    /// log. Two nudges (0.2s / 1.2s) cover slow audio hand-back;
    /// JS dedupes bursts. Save flush on resign does not touch
    /// audio (checked: only __rmSaveFlush).
    private func recordNativeDiagnostic(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        nativeDiagnostics.append("[\(stamp)] \(line)")
        if nativeDiagnostics.count > 100 {
            nativeDiagnostics.removeFirst(
                nativeDiagnostics.count - 100)
        }
        NSLog("RMPlayer: \(line)")
    }

    /// Log foreground-trigger -> audible elapsed once per
    /// cycle (v2.4) and clear the cycle timestamp.
    private func logAudioRecoveryElapsed(via: String) {
        guard let started = audioRecoveryStartedAt else {
            return
        }
        audioRecoveryStartedAt = nil
        let ms = Int(Date().timeIntervalSince(started)
            * 1000)
        recordNativeDiagnostic(
            "audio recovery elapsed=\(ms)ms via=\(via)")
    }

    func scheduleAudioRecovery(reason: String) {
        if audioRecoveryStartedAt == nil {
            audioRecoveryStartedAt = Date()
        }
        nativeAudio.resumeForForeground()
        // A foreground signal ends the background cycle for
        // the standard-pause strategy; the next resign must
        // suspend again.
        backgroundAudioHandled = false
        // Foreground return: do NOT stop the background
        // keep-alive tone in the same second as the JS
        // resume (device log 2026-12-31: keep-alive stop
        // and foreground triggers all at 10:07:57, first
        // resume then failed "Failed to start the audio
        // device"). Keep it running until JS confirms
        // output (audio-ok bridge) or an 8s safety timeout,
        // so the session hand-back has no gap.
        armKeepAliveDelayedStop()
        let sessionOK = AppDelegate.activatePlaybackAudioSession()
        AppDelegate.activatePlaybackAudioSessionWithRetries()
        audioRecoverySequence += 1
        let seq = audioRecoverySequence
        // v2.4 fast path: this game proved the WebAudio
        // route dies on backgrounding and native takeover
        // is the fix (remembered per game). Go straight to
        // native; first nudge almost immediately instead
        // of after the 0.2s hand-back wait. The second
        // nudge stays as a safety net (JS dedupes: active
        // -> resume only, pending -> ignored).
        let identity = GameStore.shared.identitySeed
        let fastNative = nativeAudioFallbackEnabled
            && pageLoaded && isGameRunning
            && NativeAudioMemory.isRemembered(
                identity: identity)
        recordNativeDiagnostic(
            "native trigger #\(seq) \(reason) session=" +
            "\(sessionOK ? "ok" : "FAIL") route=" +
            AppDelegate.audioRouteDescription() +
            (fastNative
                ? " fastNative=remembered(\(identity ?? "?"))"
                : ""))
        let delays: [Double] = fastNative
            ? [0.05, 1.2] : [0.2, 1.2]
        for (index, delay) in delays.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                [weak self] in
                guard let self = self, let webView = self.webView
                else { return }
                // Completion handler is the receipt: device log
                // 2026-12-30 (v1.10) had native trigger lines with
                // no JS resume lines, and no way to tell whether
                // JS never ran or ran and stayed silent. The JS
                // entry logs unconditionally and returns an ack;
                // result/error/no-ack are recorded natively and
                // included in the copied diagnostics log.
                var completed = false
                let entryFn = fastNative
                    ? "__rmFastNativeResume"
                    : "__rmResumeAudio"
                let js = "window.__rmDiag && window.__rmDiag(" +
                    "'native trigger #\(seq) \(reason) session=" +
                    "\(sessionOK ? "ok" : "FAIL")');" +
                    "(window.\(entryFn) ? " +
                    "window.\(entryFn)('\(reason)', \(seq)) " +
                    ": 'missing __rmResumeAudio');"
                webView.evaluateJavaScript(js) { [weak self] result, error in
                    completed = true
                    guard let self = self else { return }
                    if let error = error {
                        self.recordNativeDiagnostic(
                            "audio JS ack #\(seq) nudge \(index + 1) " +
                            "ERROR \(error.localizedDescription)")
                        return
                    }
                    self.recordNativeDiagnostic(
                        "audio JS ack #\(seq) nudge \(index + 1) " +
                        "result=\(String(describing: result))")
                    // Missing recovery function = bootstrap never
                    // ran in this page. Re-inject it live and
                    // retry once instead of logging missing
                    // forever (v1.11 device log: every ack was
                    // missing __rmResumeAudio).
                    if String(describing: result)
                        .contains("missing") {
                        let bootstrap = Self.bootstrapJS(
                            fps: self.fpsEnabled,
                            resolutionMode: self.resolutionMode,
                            displayScaleMode: self.displayScaleMode,
                            diag: self.diagEnabled,
                            physicalMemoryMB: Int(
                                ProcessInfo.processInfo.physicalMemory
                                / 1_048_576),
                            imageFileCount: self.lastCandidate?
                                .subdirCounts["img"]
                                ?? UserDefaults.standard.integer(
                                    forKey: "lastImageFileCount"),
                            previousTermination:
                                self.previousTerminationReason,
                            nativeAudioEnabled:
                                self.nativeAudioFallbackEnabled)
                        self.webView.evaluateJavaScript(
                            bootstrap + "\n" + js
                        ) { [weak self] result2, error2 in
                            self?.recordNativeDiagnostic(
                                "audio JS ack #\(seq) nudge " +
                                "\(index + 1) retry-after-reinject " +
                                "result=" +
                                "\(String(describing: result2)) " +
                                "error=" +
                                "\(String(describing: error2))")
                        }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    [weak self] in
                    if !completed {
                        self?.recordNativeDiagnostic(
                            "audio JS ack #\(seq) nudge \(index + 1) " +
                            "NO ACK within 3s (JS hung or WebContent " +
                            "frozen/killed)")
                    }
                }
            }
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        recordNativeDiagnostic("didReceiveMemoryWarning")
        nativeAudio.handleMemoryWarning()
        UserDefaults.standard.set(Date().timeIntervalSince1970,
                                  forKey: "lastMemoryWarningAt")
        webView?.evaluateJavaScript(
            "window.__rmDiag && window.__rmDiag(" +
            "'native memory warning: clearing image caches', 'warn');" +
            "(window.__rmClearImageCaches ? " +
            "window.__rmClearImageCaches('memory-warning') " +
            ": 'missing __rmClearImageCaches');"
        ) { [weak self] result, error in
            if let error = error {
                self?.recordNativeDiagnostic(
                    "memory-warning JS ERROR " +
                    "\(error.localizedDescription)")
            } else {
                self?.recordNativeDiagnostic(
                    "memory-warning JS result=" +
                    "\(String(describing: result))")
            }
        }
    }

    @objc private func appWillResignActive() {
        // Flush pending JS save writes, then force native to disk.
        webView?.evaluateJavaScript(
            "window.__rmSaveFlush && window.__rmSaveFlush();",
            completionHandler: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.saveStore?.flush()
        }
        // Act already at resign-active: by
        // didEnterBackground the process may be suspended
        // before our code runs. Dedupe inside the helpers.
        handleBackgroundAudio(reason: "willResignActive")
    }

    @objc private func appDidEnterBackground() {
        handleBackgroundAudio(reason: "didEnterBackground")
    }

    /// v2.2: standard strategy suspends WebAudio cleanly
    /// (Empo-style) and never starts the keep-alive tone;
    /// legacy strategy keeps the v1.18 keep-alive loop.
    private var backgroundAudioHandled = false

    private func handleBackgroundAudio(reason: String) {
        // Native takeover pauses with the game and resumes
        // on foreground; it does not need the WebAudio
        // suspend/keep-alive dance, but that still runs so
        // the engine side stays clean if native stops.
        nativeAudio.pauseForBackground()
        if audioBackgroundStrategy == 1 {
            startBackgroundKeepAlive(reason: reason)
            return
        }
        if backgroundAudioHandled {
            recordNativeDiagnostic(
                "audio standard-pause already handled " +
                "this background cycle (trigger \(reason))")
            return
        }
        backgroundAudioHandled = true
        autoReloadedThisBackgroundCycle = false
        lastKeepAliveOutcome = "standard-pause"
        recordNativeDiagnostic(
            "audio standard-pause (\(reason)): suspending " +
            "WebAudio, no keep-alive")
        webView?.evaluateJavaScript(
            "window.__rmSuspendAudioForBackground ? " +
            "window.__rmSuspendAudioForBackground" +
            "('\(reason)') : 'missing suspend fn';"
        ) { [weak self] result, error in
            self?.recordNativeDiagnostic(
                "audio standard-pause JS result=" +
                "\(String(describing: result)) " +
                "error=\(String(describing: error))")
        }
    }

    /// Prevention over rescue (v1.18): loop a near-silent
    /// native tone while backgrounded so iOS does not tear
    /// down the audio session / WebAudio output route.
    /// Each background cycle resets the one-auto-reload
    /// allowance. Start result is logged: under
    /// LiveContainer the guest background mode may be
    /// limited, and the log must show whether it held.
    private func startBackgroundKeepAlive(reason: String) {
        if keepAliveStartedThisBackground {
            recordNativeDiagnostic(
                "audio keep-alive already started this " +
                "background cycle (trigger \(reason))")
            return
        }
        keepAliveStartedThisBackground = true
        autoReloadedThisBackgroundCycle = false
        let result = AppDelegate.startBackgroundKeepAlive()
        lastKeepAliveOutcome =
            AppDelegate.keepAliveState == "active"
            ? "active" : "failed"
        recordNativeDiagnostic(
            "audio keep-alive start (\(reason)): \(result) " +
            "outcome=\(lastKeepAliveOutcome)")
    }

    /// Foreground hand-back: stop keep-alive before the JS
    /// force restart, and record whether it survived the
    /// background (still playing) or was killed (failed).
    /// Only the first foreground trigger of a cycle stops
    /// it; later triggers in the burst are no-ops.
    private var keepAliveStopArmed = false

    /// Arm the one-shot delayed keep-alive stop for this
    /// foreground return (see scheduleAudioRecovery).
    private func armKeepAliveDelayedStop() {
        guard keepAliveStartedThisBackground,
              !keepAliveStopArmed else { return }
        keepAliveStopArmed = true
        recordNativeDiagnostic(
            "audio keep-alive held during recovery " +
            "(stops on JS audio-ok or in 8s)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            [weak self] in
            guard let self = self,
                  self.keepAliveStartedThisBackground else {
                return
            }
            self.recordNativeDiagnostic(
                "audio keep-alive safety timeout stop")
            self.stopBackgroundKeepAliveIfNeeded()
        }
    }

    private func stopBackgroundKeepAliveIfNeeded() {
        guard keepAliveStartedThisBackground else { return }
        keepAliveStartedThisBackground = false
        keepAliveStopArmed = false
        let result = AppDelegate.stopBackgroundKeepAlive()
        // Re-activate immediately after stopping so the
        // session never sits deactivated between the
        // keep-alive tone ending and WebAudio resuming.
        let sessionOK = AppDelegate.activatePlaybackAudioSession()
        lastKeepAliveOutcome =
            AppDelegate.keepAliveState == "failed"
            ? "failed" : "active"
        recordNativeDiagnostic(
            "audio \(result) outcome=\(lastKeepAliveOutcome) " +
            "session-reactivate=\(sessionOK ? "ok" : "FAIL")")
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        if message.name == "rmAudio" {
            if let payload = message.body as? [String: Any],
               let type = payload["type"] as? String {
                let bgm = payload["bgm"] as? String ?? "?"
                switch type {
                case "hard-reset":
                    recordNativeDiagnostic(
                        "audio hard-reset requested bgm=\(bgm)")
                    let result =
                        AppDelegate.hardResetAudioSession()
                    recordNativeDiagnostic(
                        "audio hard-reset done \(result)")
                    let volume = AVAudioSession.sharedInstance()
                        .outputVolume
                    if volume < 0.2 {
                        recordNativeDiagnostic(
                            "audio hard-reset: system volume " +
                            "low (\(volume)); user should " +
                            "raise volume")
                    }
                case "audio-ok":
                    let via = payload["via"] as? String ?? "?"
                    recordNativeDiagnostic(
                        "audio JS confirmed output via=\(via); " +
                        "stopping keep-alive")
                    logAudioRecoveryElapsed(via: via)
                    stopBackgroundKeepAliveIfNeeded()
                case "native-fallback-start":
                    let why = payload["why"] as? String ?? "?"
                    recordNativeDiagnostic(
                        "audio native fallback start " +
                        "requested why=\(why) bgm=\(bgm)")
                    nativeAudio.rootURL =
                        schemeHandler.rootURL ?? currentGameRoot
                    nativeAudio.start(
                        bgm: payload["bgm"] as? [String: Any],
                        bgs: payload["bgs"] as? [String: Any],
                        encryptionKey:
                            payload["encryptionKey"] as? String
                    ) { [weak self] ok, detail in
                        DispatchQueue.main.async {
                            guard let self = self else {
                                return
                            }
                            if ok {
                                self.stopBackgroundKeepAliveIfNeeded()
                                self.logAudioRecoveryElapsed(
                                    via: "native-fallback(\(why))")
                                // Full proof chain only:
                                // peak=0 + hard reset +
                                // still silent + native now
                                // playing. Remember it so
                                // the next foreground return
                                // takes the fast path.
                                if why == "peak-zero-after-hard-reset" {
                                    let identity = GameStore
                                        .shared.identitySeed
                                    NativeAudioMemory.record(
                                        identity: identity)
                                    self.recordNativeDiagnostic(
                                        "native audio memory "
                                        + "recorded for "
                                        + "\(identity ?? "?")"
                                        + " (next foreground "
                                        + "return: fast path)")
                                }
                            }
                            let safeDetail = detail
                                .replacingOccurrences(
                                    of: "'", with: "")
                            self.webView.evaluateJavaScript(
                                "window.__rmSetNativeAudioActive" +
                                " && window." +
                                "__rmSetNativeAudioActive(" +
                                "\(ok ? "true" : "false"), " +
                                "'\(safeDetail)');",
                                completionHandler: nil)
                        }
                    }
                case "native-track":
                    if let track = payload["track"]
                        as? [String: Any],
                       let kind = track["kind"] as? String,
                       let name = track["name"] as? String {
                        nativeAudio.syncTrack(
                            kind: kind, name: name,
                            volume: (track["volume"]
                                as? NSNumber)?.doubleValue
                                ?? 0.9,
                            encryptionKey:
                                payload["encryptionKey"]
                                as? String)
                    }
                case "native-stop-track":
                    let kind = payload["kind"] as? String
                        ?? "bgm"
                    let why = payload["why"] as? String ?? "?"
                    nativeAudio.stopTrackSync(kind: kind,
                                              why: why)
                    // If that was the last track the player
                    // deactivates itself; mirror in JS so
                    // sync hooks stop firing.
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.5) { [weak self] in
                        guard let self = self,
                              !self.nativeAudio.isActive
                        else { return }
                        self.webView.evaluateJavaScript(
                            "window.__rmSetNativeAudioActive" +
                            " && window." +
                            "__rmSetNativeAudioActive(" +
                            "false, 'no tracks left');",
                            completionHandler: nil)
                    }
                case "native-volume":
                    let kind = payload["kind"] as? String
                        ?? "bgm"
                    nativeAudio.setVolume(
                        kind: kind,
                        volume: (payload["volume"]
                            as? NSNumber)?.doubleValue ?? 0.9)
                case "native-se":
                    let kind = payload["kind"] as? String
                        ?? "se"
                    let name = payload["name"] as? String ?? ""
                    nativeAudio.playOneShot(
                        kind: kind, name: name,
                        volume: (payload["volume"]
                            as? NSNumber)?.doubleValue ?? 0.9,
                        encryptionKey:
                            payload["encryptionKey"] as? String)
                case "native-resume":
                    nativeAudio.resumeForForeground()
                case "native-stop":
                    let why = payload["why"] as? String ?? "?"
                    recordNativeDiagnostic(
                        "audio native fallback stop " +
                        "requested why=\(why)")
                    nativeAudio.stopAll(why: why)
                case "silent-reload-prompt":
                    recordNativeDiagnostic(
                        "audio silent after hard reset + " +
                        "fallback bgm=\(bgm); prompting reload")
                    promptReloadForSilentAudio()
                default:
                    recordNativeDiagnostic(
                        "audio bridge unknown type=\(type)")
                }
                return
            }
            AppDelegate.activatePlaybackAudioSession()
            return
        }
        if message.name == "rmSave" {
            saveStore?.handle(message: message.body)
            return
        }
        if message.name == "rmOverlay" {
            handleOverlayMessage(message.body)
            return
        }
        guard message.name == "rmCopyLog" else { return }
        // v1.25 payload: {mode, log, memory}; a plain
        // string (older JS) is treated as the full log.
        var log = message.body as? String ?? ""
        var copyMode = "full"
        var jsMemory = ""
        if let payload = message.body as? [String: Any] {
            log = payload["log"] as? String ?? ""
            copyMode = payload["mode"] as? String ?? "full"
            jsMemory = payload["memory"] as? String ?? ""
        }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"]
            as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"]
            as? String ?? "?"
        let gameInfo = UserDefaults.standard.string(
            forKey: "lastDiagnosticsText") ?? "（无游戏诊断信息）"
        let terminationText: String
        switch previousTerminationReason {
        case "normal": terminationText = "正常退出"
        case "webcontent-killed":
            terminationText = "WebContent 进程被系统回收（疑似内存）"
        default: terminationText = "未知（首次启动/旧版/整 App 被杀）"
        }
        let nativeSection = nativeDiagnostics.isEmpty ? ""
            : "\n---- 原生侧记录 ----\n" +
              nativeDiagnostics.joined(separator: "\n") + "\n"
        let settings = "当前设置：画质=\(resolutionModeName) " +
            "缩放=\(displayScaleModeName) " +
            "帧率内存=\(fpsEnabled ? "开" : "关") " +
            "诊断=\(diagEnabled ? "开" : "关") " +
            "虚拟按键=\(virtualKeysEnabled ? "开" : "关") " +
            "防息屏=\(keepAwakeEnabled ? "开" : "关") " +
            "声音策略=\(audioBackgroundStrategyName) " +
            "原生兜底=\(nativeAudioFallbackEnabled ? "自动" : "关")" +
            "（\(nativeAudio.statusSummary)）" +
            " 兜底记忆=\(nativeAudioMemoryEnabled ? "开" : "关")" +
            "(\(nativeAudioMemoryCount)个游戏" +
            (NativeAudioMemory.isRemembered(
                identity: GameStore.shared.identitySeed)
                ? ",本游戏已记住" : "") + ")\n" +
            "内存快照：\(memorySummaryText())" +
            (jsMemory.isEmpty ? "" : " JS: \(jsMemory)") +
            "（壳=壳进程 footprint，缓存为 JS 估算，" +
            "WebContent 进程内存不可测）\n"
        let header = "RM Player v\(version) (\(build)) " +
                     (copyMode == "compact" ? "精简" : "完整") +
                     "诊断日志\n" +
                     "上次终止原因：\(terminationText)" +
                     "（\(previousTerminationReason)）\n" +
                     settings + gameInfo + "\n----\n"
        let copied = header +
            (log.isEmpty ? "（日志为空）" : log) + nativeSection
        UIPasteboard.general.string = copied
        simpleAlert(
            title: "已复制\(copyMode == "compact" ? "精简" : "完整")日志",
            message: "共 \(copied.count) 字，已复制到剪贴板，" +
                "粘贴发给 Muse 即可。")
    }

    /// rmOverlay bridge: JS stats (FPS + cache estimate)
    /// and diagnostics lines for the native overlays.
    private func handleOverlayMessage(_ body: Any) {
        guard let payload = body as? [String: Any],
              let type = payload["type"] as? String else { return }
        switch type {
        case "stats":
            if let fps = payload["fps"] as? NSNumber {
                lastJSFps = fps.intValue
                lastJSFpsAt = Date()
            }
            if let cache = payload["cacheMB"] as? NSNumber {
                lastJSCacheMB = cache.doubleValue
            }
            if let canvas = payload["canvasMB"] as? NSNumber {
                lastJSCanvasMB = canvas.doubleValue
            }
            refreshStatsLabel()
        case "diag":
            let on = payload["on"] as? Bool ?? false
            if on, let lines = payload["lines"]
                as? [[String: Any]] {
                let text = NSMutableAttributedString()
                for (index, line) in lines.enumerated() {
                    let level = line["level"] as? String ?? "info"
                    let body = line["text"] as? String ?? ""
                    let color: UIColor
                    switch level {
                    case "error":
                        color = UIColor(red: 1, green: 0.42,
                                        blue: 0.42, alpha: 1)
                    case "warn":
                        color = UIColor(red: 1, green: 0.85,
                                        blue: 0.35, alpha: 1)
                    default:
                        color = .white
                    }
                    text.append(NSAttributedString(
                        string: body + (index < lines.count - 1
                                        ? "\n" : ""),
                        attributes: [
                            .foregroundColor: color,
                            .font: UIFont.monospacedSystemFont(
                                ofSize: 10, weight: .regular),
                        ]))
                }
                diagTextView.attributedText =
                    text.length > 0 ? text
                    : NSAttributedString(
                        string: "诊断日志已开启，等待事件…",
                        attributes: [
                            .foregroundColor: UIColor.white,
                            .font: UIFont.monospacedSystemFont(
                                ofSize: 10, weight: .regular),
                        ])
            }
            updateNativeOverlayVisibility()
        default:
            break
        }
    }

    /// Present an alert, or queue it if another alert is
    /// up / the view is not in a window yet. Device v1.17:
    /// the silent-reload prompt was silently dropped
    /// ("alert busy") behind the memory-recovery alert.
    /// Queued alerts retry every second until presented.
    private func presentAlertQueued(_ alert: UIAlertController,
                                    label: String) {
        guard view.window != nil,
              presentedViewController == nil else {
            pendingAlerts.append((label: label, alert: alert))
            recordNativeDiagnostic(
                "alert queued (\(label)); pending=" +
                "\(pendingAlerts.count)")
            scheduleAlertQueueDrain()
            return
        }
        recordNativeDiagnostic("alert presented (\(label))")
        present(alert, animated: true)
    }

    private func scheduleAlertQueueDrain() {
        guard !alertQueueDrainScheduled else { return }
        alertQueueDrainScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            [weak self] in
            guard let self = self else { return }
            self.alertQueueDrainScheduled = false
            guard !self.pendingAlerts.isEmpty else { return }
            guard self.view.window != nil,
                  self.presentedViewController == nil else {
                self.scheduleAlertQueueDrain()
                return
            }
            let next = self.pendingAlerts.removeFirst()
            self.recordNativeDiagnostic(
                "alert presented from queue (\(next.label)); " +
                "pending=\(self.pendingAlerts.count)")
            self.present(next.alert, animated: true)
            if !self.pendingAlerts.isEmpty {
                self.scheduleAlertQueueDrain()
            }
        }
    }

    /// Shared reload: flush saves, rebuild scripts, load
    /// the start URL cache-bypassing. Returns to title;
    /// saves survive in the native save bridge.
    private func reloadGameForSilentAudio(reason: String) {
        recordNativeDiagnostic(
            "silent-audio reload (\(reason))")
        webView.evaluateJavaScript(
            "window.__rmSaveFlush && window.__rmSaveFlush();",
            completionHandler: nil)
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.3) { [weak self] in
            self?.saveStore?.flush()
            self?.refreshUserScripts()
            self?.webView.load(URLRequest(
                url: GameSchemeHandler.startURL,
                cachePolicy: .reloadIgnoringLocalCacheData))
        }
    }

    /// JS measured output peak=0 even after a native session
    /// hard reset and a direct-to-destination fallback player:
    /// the destination route itself is dead and only a page
    /// reload rebuilds it.
    /// v1.18: if background keep-alive failed this cycle,
    /// auto-reload ONCE (saves kept, back to title) and
    /// explain, instead of leaving a silent stalemate
    /// behind a prompt the user may never see. Otherwise
    /// prompt with a choice; the prompt queues if another
    /// alert is up instead of being dropped.
    private func promptReloadForSilentAudio() {
        if lastKeepAliveOutcome == "failed",
           !autoReloadedThisBackgroundCycle {
            autoReloadedThisBackgroundCycle = true
            recordNativeDiagnostic(
                "audio silent + keep-alive failed: " +
                "auto-reloading once this background cycle")
            reloadGameForSilentAudio(
                reason: "auto, keep-alive failed")
            let alert = UIAlertController(
                title: "声音已自动重载",
                message: "切后台回来检测到声道无输出，后台" +
                    "保活也未能保持，已自动重载一次恢复" +
                    "声音。存档保留，游戏回到标题画面，" +
                    "未存档进度丢失。",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(
                title: "好", style: .default))
            presentAlertQueued(alert, label: "silent-auto-reload")
            return
        }
        let volume = Int(AVAudioSession.sharedInstance()
            .outputVolume * 100)
        let alert = UIAlertController(
            title: "声音仍未恢复",
            message: "已重置音频通道仍无声（当前系统音量约 " +
                "\(volume)%）。重载游戏通常可恢复声音，" +
                "存档保留，但会回到标题画面，未存档进度丢失。",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(
            title: "先这样", style: .cancel) { [weak self] _ in
            self?.recordNativeDiagnostic(
                "silent-reload prompt: user chose continue")
        })
        alert.addAction(UIAlertAction(
            title: "重载游戏", style: .default) { [weak self] _ in
            self?.recordNativeDiagnostic(
                "silent-reload prompt: user chose reload")
            self?.reloadGameForSilentAudio(
                reason: "user chose reload")
        })
        presentAlertQueued(alert, label: "silent-reload-prompt")
    }

    func simpleAlert(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message,
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        presentAlertQueued(alert, label: title)
    }

    // MARK: - Virtual keys

    private var virtualKeyDownAt: [String: Date] = [:]

    private func buildVirtualKeys() {
        virtualKeysView = VirtualKeysView(frame: view.bounds)
        virtualKeysView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        virtualKeysView.isHidden = true
        virtualKeysView.keyHandler = {
            [weak self] type, key, code, keyCode, name in
            // Rapid taps: hold trigger keys >=50ms before the
            // keyup injection so the scene polls isTriggered
            // for 2+ frames (JS defers too; belt and braces).
            if type == "keydown" {
                self?.virtualKeyDownAt[name] = Date()
            } else if type == "keyup",
                      ["ok", "cancel", "escape", "menu"]
                        .contains(name),
                      let downAt = self?.virtualKeyDownAt[name] {
                let held = Date().timeIntervalSince(downAt)
                self?.virtualKeyDownAt[name] = nil
                if held < 0.05 {
                    let wait = 0.05 - held
                    self?.recordNativeDiagnostic(
                        "virtual key keyup \(name) native " +
                        "deferred \(Int(wait * 1000))ms")
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + wait) { [weak self] in
                        self?.injectVirtualKey(
                            type: type, key: key, code: code,
                            keyCode: keyCode, name: name)
                    }
                    return
                }
            }
            self?.injectVirtualKey(type: type, key: key,
                                   code: code, keyCode: keyCode,
                                   name: name)
        }
        view.addSubview(virtualKeysView)
        view.bringSubviewToFront(virtualKeysView)
        view.bringSubviewToFront(menuButton)
    }

    private func injectVirtualKey(type: String, key: String,
                                  code: String, keyCode: Int,
                                  name: String) {
            func esc(_ v: String) -> String {
                v.replacingOccurrences(of: "\\", with: "\\\\")
                 .replacingOccurrences(of: "'", with: "\\'")
            }
            let js = "(window.__rmKey ? window.__rmKey(" +
                "'\(esc(type))','\(esc(key))','\(esc(code))'," +
                "\(keyCode),'\(esc(name))') " +
                ": 'missing __rmKey');"
        webView.evaluateJavaScript(js) {
                [weak self] result, error in
                if let error = error {
                    self?.recordNativeDiagnostic(
                        "virtual key \(type) \(name) ERROR " +
                        "\(error.localizedDescription)")
                } else {
                    // Every tap leaves a native receipt: v1.13
                    // confirm taps had no log line at all, so
                    // there was no way to tell touch-miss from
                    // JS-miss. Log success too, not only missing.
                    self?.recordNativeDiagnostic(
                        "virtual key \(type) \(name) " +
                        "result=\(String(describing: result))")
                }
            }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Keep everything inside the game origin; external links are dropped.
        if let url = navigationAction.request.url,
           url.scheme != GameSchemeHandler.scheme,
           url.scheme != "about" {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView,
                 didFail navigation: WKNavigation!,
                 withError error: Error) {
        recordNativeDiagnostic(
            "navigation didFail \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        recordNativeDiagnostic(
            "navigation didFailProvisional " +
            "\(error.localizedDescription)")
    }

    /// WebContent process killed (almost always jetsam/memory on
    /// image-sequence-heavy games at scene changes): record it so
    /// the next diagnostics header says so, flush native saves,
    /// auto-reload, and tell the user progress is whatever the
    /// last save holds. Without this the page silently restarts
    /// and looks like the game rebooted itself (2026-12-30).
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webContentTerminationCount += 1
        previousTerminationReason = "webcontent-killed"
        UserDefaults.standard.set("webcontent-killed",
                                  forKey: "lastTerminationReason")
        UserDefaults.standard.set(Date().timeIntervalSince1970,
                                  forKey: "lastWebContentKilledAt")
        recordNativeDiagnostic(
            "webViewWebContentProcessDidTerminate " +
            "count=\(webContentTerminationCount) (suspected memory)")
        saveStore?.flush()
        nativeAudio.stopAll(why: "webcontent terminated")
        refreshUserScripts()
        // Native overlays survive the reload by design;
        // re-assert visibility/front order anyway.
        updateNativeOverlayVisibility()
        webView.load(URLRequest(
            url: GameSchemeHandler.startURL,
            cachePolicy: .reloadIgnoringLocalCacheData))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            [weak self] in
            guard let self = self else { return }
            let imageCount = self.lastCandidate?.subdirCounts["img"]
                ?? UserDefaults.standard.integer(
                    forKey: "lastImageFileCount")
            // Concrete next steps, not just "it restarted":
            // the diagnostics overlay itself costs memory,
            // low-res caps the canvas, and re-entering from
            // a save avoids replaying the peak that jetsam'd.
            var hints: [String] = []
            if self.diagEnabled {
                hints.append("在主界面「设置」关掉诊断日志浮层")
            }
            if imageCount >= 10000 && self.resolutionMode < 2 {
                hints.append("在主界面「设置」切到超低清 640×360")
            } else if self.resolutionMode == 2 {
                hints.append("保持超低清模式开启")
            } else if !self.lowResEnabled {
                hints.append("开启低清模式")
            }
            hints.append("存档后重新进入刚才的场景")
            self.simpleAlert(
                title: "已自动恢复",
                message: "游戏页面刚被系统回收内存，已自动重新加载，" +
                    "回到标题画面。进度以最近一次存档为准，" +
                    "未存档部分可能丢失。建议：" +
                    hints.joined(separator: "；") + "。")
        }
    }
}

// MARK: - Virtual keys overlay

/// Customisable virtual-key layout. v1.26 settings
/// (size/opacity/spacing/margin/left-handed/visibility)
/// are kept as the migration source for the v2.1 free
/// layout; new installs get the same default arrangement.
struct VirtualKeySettings {
    var size: Double = 58
    var opacity: Double = 0.30
    var spacing: Double = 6
    var margin: Double = 14
    var leftHanded: Bool = false
    var showDirection: Bool = true
    var showConfirm: Bool = true
    var showCancel: Bool = true
    var showMenu: Bool = true
    var showShift: Bool = true
    var iconLabels: Bool = false

    static func load() -> VirtualKeySettings {
        let d = UserDefaults.standard
        var v = VirtualKeySettings()
        if let x = d.object(forKey: "vkSize") as? Double {
            v.size = min(max(x, 40), 88)
        }
        if let x = d.object(forKey: "vkOpacity") as? Double {
            v.opacity = min(max(x, 0.10), 0.85)
        }
        if let x = d.object(forKey: "vkSpacing") as? Double {
            v.spacing = min(max(x, 2), 18)
        }
        if let x = d.object(forKey: "vkMargin") as? Double {
            v.margin = min(max(x, 4), 48)
        }
        v.leftHanded = d.bool(forKey: "vkLeftHanded")
        func flag(_ key: String) -> Bool {
            d.object(forKey: key) as? Bool ?? true
        }
        v.showDirection = flag("vkShowDirection")
        v.showConfirm = flag("vkShowConfirm")
        v.showCancel = flag("vkShowCancel")
        v.showMenu = flag("vkShowMenu")
        v.showShift = flag("vkShowShift")
        v.iconLabels = d.bool(forKey: "vkIconLabels")
        return v
    }

    func save() {
        let d = UserDefaults.standard
        d.set(size, forKey: "vkSize")
        d.set(opacity, forKey: "vkOpacity")
        d.set(spacing, forKey: "vkSpacing")
        d.set(margin, forKey: "vkMargin")
        d.set(leftHanded, forKey: "vkLeftHanded")
        d.set(showDirection, forKey: "vkShowDirection")
        d.set(showConfirm, forKey: "vkShowConfirm")
        d.set(showCancel, forKey: "vkShowCancel")
        d.set(showMenu, forKey: "vkShowMenu")
        d.set(showShift, forKey: "vkShowShift")
        d.set(iconLabels, forKey: "vkIconLabels")
    }

    static func reset() {
        VirtualKeySettings().save()
        VirtualKeyLayout.resetToDefault()
    }
}

/// One freely-placed virtual button (v2.1). Centre is
/// stored relative (0-1) so the layout survives
/// rotation and different screen sizes; size is pt.
struct VirtualButtonItem: Codable, Equatable {
    var id: String
    var label: String
    var key: String
    var code: String
    var keyCode: Int
    /// MV/MZ Input state name for built-ins ("ok",
    /// "up", ...); "custom-<id>" for added keyboard
    /// buttons so timers/state never collide.
    var name: String
    var x: Double
    var y: Double
    var size: Double
    var opacity: Double

    func clamped() -> VirtualButtonItem {
        var v = self
        v.x = min(max(v.x, 0.02), 0.98)
        v.y = min(max(v.y, 0.03), 0.97)
        v.size = min(max(v.size, 32), 110)
        v.opacity = min(max(v.opacity, 0.08), 0.9)
        return v
    }
}

/// One alignment guide line shown while dragging a button
/// in the editor (v2.2). `vertical` lines run top-bottom at
/// x = position; horizontal lines at y = position. All in
/// the editor canvas coordinate space (points).
struct SnapGuide: Equatable {
    var vertical: Bool
    var position: Double
}

/// Pure snap calculation (mirrored in Tests/test_logic.py):
/// given the dragged button centre/size, the other buttons'
/// frames and the canvas size, snap the centre so the
/// dragged button's left/centre/right (or top/centre/
/// bottom) aligns with another button's edge/centre or the
/// canvas centre, when within `threshold` points. Returns
/// the adjusted centre and the guide lines to draw.
enum ButtonSnap {
    static func snap(
        centerX: Double, centerY: Double, size: Double,
        others: [(x: Double, y: Double, size: Double)],
        canvasW: Double, canvasH: Double,
        threshold: Double = 7
    ) -> (x: Double, y: Double, guides: [SnapGuide]) {
        func bestAxis(
            _ centre: Double, _ lines: [Double]
        ) -> (delta: Double, line: Double)? {
            // Dragged anchors: leading edge, centre, trailing.
            let anchors = [centre - size / 2, centre,
                           centre + size / 2]
            var best: (delta: Double, line: Double)?
            for line in lines {
                for anchor in anchors {
                    let delta = line - anchor
                    if abs(delta) <= threshold,
                       best == nil
                        || abs(delta) < abs(best!.delta) {
                        best = (delta, line)
                    }
                }
            }
            return best
        }
        var xLines = [canvasW / 2]
        var yLines = [canvasH / 2]
        for o in others {
            xLines += [o.x - o.size / 2, o.x, o.x + o.size / 2]
            yLines += [o.y - o.size / 2, o.y, o.y + o.size / 2]
        }
        var guides: [SnapGuide] = []
        var x = centerX
        var y = centerY
        if let hit = bestAxis(centerX, xLines) {
            x += hit.delta
            guides.append(SnapGuide(vertical: true,
                                    position: hit.line))
        }
        if let hit = bestAxis(centerY, yLines) {
            y += hit.delta
            guides.append(SnapGuide(vertical: false,
                                    position: hit.line))
        }
        return (x, y, guides)
    }
}

enum VirtualKeyLayout {
    private static let defaultsKey = "vkLayoutV2"

    /// Per-game layout storage (v2.2, Empo-style): each game
    /// keeps its own layout under its identity seed; games
    /// without one start from the global layout. Editing
    /// while a game is selected writes that game's layout.
    static var storageKey: String {
        if let seed = GameStore.shared.identitySeed,
           !seed.isEmpty {
            return defaultsKey + "." + seed
        }
        return defaultsKey
    }
    /// Reference landscape size the default/migrated
    /// positions are computed against.
    static let refW: Double = 852
    static let refH: Double = 393

    private static func stored(
        _ key: String) -> [VirtualButtonItem]? {
        guard let data = UserDefaults.standard.data(
                forKey: key),
              let items = try? JSONDecoder().decode(
                [VirtualButtonItem].self, from: data),
              !items.isEmpty else { return nil }
        return items.map { $0.clamped() }
    }

    static func load() -> [VirtualButtonItem] {
        if let items = stored(storageKey) {
            return items
        }
        // A game with no layout of its own starts from the
        // global layout (not saved per-game until edited).
        if storageKey != defaultsKey,
           let global = stored(defaultsKey) {
            return global
        }
        // First v2.1 launch: migrate v1.26 settings so
        // size/opacity/handedness/visibility survive.
        let migrated = defaultItems(
            settings: VirtualKeySettings.load())
        save(migrated)
        return migrated
    }

    static func save(_ items: [VirtualButtonItem]) {
        if let data = try? JSONEncoder().encode(
                items.map { $0.clamped() }) {
            UserDefaults.standard.set(data,
                                      forKey: storageKey)
        }
    }

    static func resetToDefault() {
        save(defaultItems(settings: VirtualKeySettings()))
    }

    static func defaultItems(
        settings s: VirtualKeySettings
    ) -> [VirtualButtonItem] {
        let size = s.size
        let gap = s.spacing
        let margin = s.margin
        func rel(_ cx: Double, _ cy: Double)
            -> (Double, Double) {
            (cx / refW, cy / refH)
        }
        var items: [VirtualButtonItem] = []
        func add(_ id: String, _ label: String,
                 _ icon: String, _ key: String,
                 _ code: String, _ keyCode: Int,
                 _ name: String,
                 _ cx: Double, _ cy: Double) {
            let (x, y) = rel(cx, cy)
            items.append(VirtualButtonItem(
                id: id,
                label: s.iconLabels ? icon : label,
                key: key, code: code, keyCode: keyCode,
                name: name, x: x, y: y,
                size: size, opacity: s.opacity))
        }
        // D-pad block: 3 wide, 2 tall, bottom corner.
        let dpadW = size * 3 + gap * 2
        let dpadX = s.leftHanded
            ? refW - margin - dpadW : margin
        let bottomY = refH - margin - size / 2
        let upY = bottomY - size - gap
        if s.showDirection {
            add("up", "↑", "↑", "ArrowUp", "ArrowUp",
                38, "up",
                dpadX + size + gap + size / 2, upY)
            add("left", "←", "←", "ArrowLeft",
                "ArrowLeft", 37, "left",
                dpadX + size / 2, bottomY)
            add("down", "↓", "↓", "ArrowDown",
                "ArrowDown", 40, "down",
                dpadX + size + gap + size / 2, bottomY)
            add("right", "→", "→", "ArrowRight",
                "ArrowRight", 39, "right",
                dpadX + size * 2 + gap * 2 + size / 2,
                bottomY)
        }
        var actions: [(String, String, String, String,
                       String, Int, String)] = []
        if s.showMenu {
            actions.append(("menu", "菜单", "☰", "Escape",
                            "Escape", 27, "escape"))
        }
        if s.showShift {
            actions.append(("shift", "冲刺", "»", "Shift",
                            "ShiftLeft", 16, "shift"))
        }
        if s.showCancel {
            actions.append(("cancel", "取消", "✕",
                            "Escape", "Escape", 27,
                            "cancel"))
        }
        if s.showConfirm {
            actions.append(("ok", "确定", "✓", "Enter",
                            "Enter", 13, "ok"))
        }
        if !actions.isEmpty {
            let totalW = Double(actions.count) * size
                + Double(actions.count - 1) * gap
            var ax = s.leftHanded
                ? margin : refW - margin - totalW
            for a in actions {
                add(a.0, a.1, a.2, a.3, a.4, a.5, a.6,
                    ax + size / 2, bottomY)
                ax += size + gap
            }
        }
        return items
    }
}

/// PC-keyboard catalogue for adding arbitrary buttons.
struct KeyboardKeySpec {
    var label: String
    var key: String
    var code: String
    var keyCode: Int
}

enum KeyboardCatalog {
    static let sections: [(title: String,
                           keys: [KeyboardKeySpec])] = {
        var letters: [KeyboardKeySpec] = []
        for (i, ch) in "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
            .enumerated() {
            letters.append(KeyboardKeySpec(
                label: String(ch),
                key: String(ch).lowercased(),
                code: "Key\(ch)", keyCode: 65 + i))
        }
        var digits: [KeyboardKeySpec] = []
        for n in 1...9 {
            digits.append(KeyboardKeySpec(
                label: "\(n)", key: "\(n)",
                code: "Digit\(n)", keyCode: 48 + n))
        }
        digits.append(KeyboardKeySpec(
            label: "0", key: "0", code: "Digit0",
            keyCode: 48))
        var fkeys: [KeyboardKeySpec] = []
        for n in 1...12 {
            fkeys.append(KeyboardKeySpec(
                label: "F\(n)", key: "F\(n)",
                code: "F\(n)", keyCode: 111 + n))
        }
        let funcs: [KeyboardKeySpec] = [
            .init(label: "空格", key: " ", code: "Space",
                  keyCode: 32),
            .init(label: "回车", key: "Enter",
                  code: "Enter", keyCode: 13),
            .init(label: "Esc", key: "Escape",
                  code: "Escape", keyCode: 27),
            .init(label: "Shift", key: "Shift",
                  code: "ShiftLeft", keyCode: 16),
            .init(label: "Ctrl", key: "Control",
                  code: "ControlLeft", keyCode: 17),
            .init(label: "Alt", key: "Alt",
                  code: "AltLeft", keyCode: 18),
            .init(label: "Tab", key: "Tab", code: "Tab",
                  keyCode: 9),
            .init(label: "⌫", key: "Backspace",
                  code: "Backspace", keyCode: 8),
            .init(label: "Del", key: "Delete",
                  code: "Delete", keyCode: 46),
            .init(label: "↑", key: "ArrowUp",
                  code: "ArrowUp", keyCode: 38),
            .init(label: "↓", key: "ArrowDown",
                  code: "ArrowDown", keyCode: 40),
            .init(label: "←", key: "ArrowLeft",
                  code: "ArrowLeft", keyCode: 37),
            .init(label: "→", key: "ArrowRight",
                  code: "ArrowRight", keyCode: 39),
            .init(label: "Home", key: "Home",
                  code: "Home", keyCode: 36),
            .init(label: "End", key: "End", code: "End",
                  keyCode: 35),
            .init(label: "PgUp", key: "PageUp",
                  code: "PageUp", keyCode: 33),
            .init(label: "PgDn", key: "PageDown",
                  code: "PageDown", keyCode: 34),
        ]
        let punct: [KeyboardKeySpec] = [
            .init(label: "-", key: "-", code: "Minus",
                  keyCode: 189),
            .init(label: "=", key: "=", code: "Equal",
                  keyCode: 187),
            .init(label: "[", key: "[",
                  code: "BracketLeft", keyCode: 219),
            .init(label: "]", key: "]",
                  code: "BracketRight", keyCode: 221),
            .init(label: ";", key: ";",
                  code: "Semicolon", keyCode: 186),
            .init(label: "'", key: "'", code: "Quote",
                  keyCode: 222),
            .init(label: ",", key: ",", code: "Comma",
                  keyCode: 188),
            .init(label: ".", key: ".", code: "Period",
                  keyCode: 190),
            .init(label: "/", key: "/", code: "Slash",
                  keyCode: 191),
            .init(label: "\\", key: "\\",
                  code: "Backslash", keyCode: 220),
            .init(label: "`", key: "`",
                  code: "Backquote", keyCode: 192),
        ]
        return [("字母", letters), ("数字", digits),
                ("功能键", funcs), ("F1–F12", fkeys),
                ("标点", punct)]
    }()
}

/// Button with a minimum 52pt touch area regardless of
/// visual size (editor crowding relief, v2.2).
final class ExpandedHitButton: UIButton {
    override func point(inside point: CGPoint,
                        with event: UIEvent?) -> Bool {
        let dx = max(0, (52 - bounds.width) / 2)
        let dy = max(0, (52 - bounds.height) / 2)
        return bounds.insetBy(dx: -dx, dy: -dy)
            .contains(point)
    }
}

final class VirtualKeysView: UIView {
    /// (type, key, code, keyCode, MV/MZ Input state name)
    var keyHandler: ((String, String, String, Int,
                      String) -> Void)?
    /// Editor mode: drag to move, tap to select, no
    /// key events are sent.
    var editing = false {
        didSet { rebuild() }
    }
    var selectedID: String? {
        didSet { refreshSelection() }
    }
    var onSelectItem: ((String) -> Void)?
    var onMoveItem: ((String, Double, Double) -> Void)?
    /// Editor alignment guides to draw (canvas coords);
    /// empty when not dragging or nothing snapped.
    var onGuidesChanged: (([SnapGuide]) -> Void)?
    private var lastGuideKey = ""
    private(set) var items: [VirtualButtonItem] = []
    private var buttons: [String: UIButton] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = true
        isMultipleTouchEnabled = true
        items = VirtualKeyLayout.load()
        rebuild()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Only the buttons receive touches; the rest
    /// passes through to the game.
    override func hitTest(_ point: CGPoint,
                          with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }

    func applyLayout(_ newItems: [VirtualButtonItem]) {
        items = newItems.map { $0.clamped() }
        rebuild()
    }

    /// Back-compat for settings preview callers.
    func applySettings(_ settings: VirtualKeySettings) {
        applyLayout(VirtualKeyLayout.load())
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        positionButtons()
    }

    private func positionButtons() {
        guard bounds.width > 0, bounds.height > 0
        else { return }
        for item in items {
            guard let button = buttons[item.id]
            else { continue }
            let size = CGFloat(item.size)
            button.frame = CGRect(
                x: CGFloat(item.x) * bounds.width - size / 2,
                y: CGFloat(item.y) * bounds.height - size / 2,
                width: size, height: size)
        }
    }

    private func refreshSelection() {
        for (id, button) in buttons {
            let selected = editing && id == selectedID
            button.layer.borderWidth = selected ? 2.5 : 1
            button.layer.borderColor = selected
                ? UIColor.systemYellow.cgColor
                : UIColor(white: 1, alpha: 0.35).cgColor
        }
    }

    private func rebuild() {
        subviews.forEach { $0.removeFromSuperview() }
        buttons.removeAll()
        for item in items {
            let button = makeButton(item)
            buttons[item.id] = button
            addSubview(button)
        }
        positionButtons()
        refreshSelection()
    }

    private func makeButton(
        _ item: VirtualButtonItem) -> UIButton {
        // Editor buttons get an expanded touch area
        // (min 52pt) so small buttons stay grabbable when
        // the layout is crowded; visual size is unchanged.
        let button = editing
            ? ExpandedHitButton(type: .custom)
            : UIButton(type: .custom)
        button.setTitle(item.label, for: .normal)
        button.titleLabel?.font = .boldSystemFont(
            ofSize: max(12, CGFloat(item.size) * 0.26))
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 0.6
        button.setTitleColor(
            UIColor(white: 1, alpha: 0.92), for: .normal)
        let idle = UIColor(white: 0,
                           alpha: CGFloat(item.opacity))
        button.backgroundColor = idle
        button.layer.cornerRadius = CGFloat(item.size) * 0.24
        button.layer.borderWidth = 1
        button.layer.borderColor =
            UIColor(white: 1, alpha: 0.35).cgColor
        button.isMultipleTouchEnabled = true
        if editing {
            button.addAction(UIAction { [weak self] _ in
                self?.selectedID = item.id
                self?.onSelectItem?(item.id)
            }, for: .touchUpInside)
            let pan = UIPanGestureRecognizer(
                target: self,
                action: #selector(dragButton(_:)))
            button.addGestureRecognizer(pan)
            button.accessibilityIdentifier = item.id
        } else {
            let down = UIAction { [weak self] _ in
                button.backgroundColor =
                    UIColor(white: 1, alpha: 0.55)
                self?.keyHandler?(
                    "keydown", item.key, item.code,
                    item.keyCode, item.name)
            }
            let up = UIAction { [weak self] _ in
                button.backgroundColor = idle
                self?.keyHandler?(
                    "keyup", item.key, item.code,
                    item.keyCode, item.name)
            }
            button.addAction(down, for: .touchDown)
            button.addAction(up, for: [.touchUpInside,
                                       .touchUpOutside,
                                       .touchCancel])
        }
        return button
    }

    @objc private func dragButton(
        _ gesture: UIPanGestureRecognizer) {
        guard editing,
              let button = gesture.view as? UIButton,
              let id = button.accessibilityIdentifier,
              bounds.width > 0, bounds.height > 0
        else { return }
        let translation = gesture.translation(in: self)
        var centre = CGPoint(
            x: button.center.x + translation.x,
            y: button.center.y + translation.y)
        gesture.setTranslation(.zero, in: self)
        if gesture.state == .began {
            selectedID = id
            onSelectItem?(id)
            bringSubviewToFront(button)
        }
        // XY snap alignment (v2.2): align edges/centres
        // with other buttons or the canvas centre, draw
        // dashed guides, light haptic on a new snap.
        if gesture.state == .changed {
            let others = items.filter { $0.id != id }.map {
                (x: $0.x * Double(bounds.width),
                 y: $0.y * Double(bounds.height),
                 size: $0.size)
            }
            let size = items.first(where: { $0.id == id })?
                .size ?? Double(button.bounds.width)
            let snapped = ButtonSnap.snap(
                centerX: Double(centre.x),
                centerY: Double(centre.y), size: size,
                others: others,
                canvasW: Double(bounds.width),
                canvasH: Double(bounds.height))
            centre = CGPoint(x: snapped.x, y: snapped.y)
            let key = snapped.guides.map {
                "\($0.vertical ? "v" : "h")\(Int($0.position))"
            }.joined(separator: ",")
            if key != lastGuideKey {
                lastGuideKey = key
                onGuidesChanged?(snapped.guides)
                if !snapped.guides.isEmpty {
                    UISelectionFeedbackGenerator()
                        .selectionChanged()
                }
            }
        }
        button.center = centre
        if gesture.state == .ended ||
            gesture.state == .cancelled {
            lastGuideKey = ""
            onGuidesChanged?([])
        }
        if gesture.state == .changed ||
            gesture.state == .ended ||
            gesture.state == .cancelled {
            let relX = Double(button.center.x / bounds.width)
            let relY = Double(button.center.y / bounds.height)
            if let idx = items.firstIndex(
                    where: { $0.id == id }) {
                items[idx].x = relX
                items[idx].y = relY
                items[idx] = items[idx].clamped()
            }
            onMoveItem?(id, relX, relY)
        }
    }
}
