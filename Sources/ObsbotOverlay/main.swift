import AppKit
import ObsbotKit
import ServiceManagement

// Debug flags (for testing without a human at the keyboard):
//   --show                 open the overlay at launch
//   --no-preview           never open the video stream
//   --debug-keys "<script>" after opening, feed key events through the real key handler.
//                          tokens: down:<key> up:<key> tap:<key> wait:<ms> close show
//                          keys: left right up down h j k l + - i o f c s a n m t return esc
//                          aim:<userPan>,<tilt>[,final]  (mouse aim in the user's frame, degrees)
//                          stick:<x>,<y>  joystick deflection (user frame, -1...1); stick:release
//                          scroll:<lines>  pscroll:<points>  pinch:<magnification>
//   --quit-after <sec>     quit after this many seconds
//   --debug-stream <sec>   open the video stream without the panel for this long
//   --debug-set-shortcut <carbonKeyCode>,<carbonModifiers>   change the hotkey through the
//                          recorder's own apply path (validation, register, save)
//   --debug-reset-shortcut  reset the hotkey to the default the same way

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let args = CommandLine.arguments
    private var statusItem: NSStatusItem!
    private var hotKey: HotKey!
    private var recorder: ShortcutRecorder!
    private var showItem: NSMenuItem!
    private var controller: CameraController!
    private var overlay: OverlayController!
    private var invertItem: NSMenuItem!
    private var loginItem: NSMenuItem!
    private var sleepItem: NSMenuItem!

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)   // also when run outside the .app bundle
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            Snapshots.render(to: URL(fileURLWithPath: args[i + 1])); exit(0)
        }
        Log.write("---- ObsbotOverlay launched (pid \(getpid())) args: \(args.dropFirst().joined(separator: " "))")

        controller = CameraController()
        let preview = args.contains("--no-preview") ? nil : CameraPreview()
        let model = OverlayModel(controller: controller, preview: preview)
        overlay = OverlayController(model: model, preview: preview)
        controller.onChange = { [weak model] s in model?.update(s) }
        controller.start()

        hotKey = HotKey { [weak self] in
            Log.write("hotkey pressed")
            self?.overlay.toggle()
        }
        let saved = Shortcut.load()
        if hotKey.register(saved) != noErr && saved != .default {
            Log.write("saved shortcut \(saved.display) is unavailable; falling back to \(Shortcut.default.display)")
            hotKey.register(.default)
        }
        recorder = ShortcutRecorder(hotKey: hotKey) { [weak self] s in self?.shortcutChanged(s) }

        buildMenu()
        shortcutChanged(hotKey.shortcut ?? saved)

        if let i = args.firstIndex(of: "--debug-set-shortcut"), i + 1 < args.count {
            let v = args[i + 1].split(separator: ",").compactMap { UInt32($0) }
            if v.count == 2 { recorder.apply(Shortcut(keyCode: v[0], modifiers: v[1])) }
        }
        if args.contains("--debug-reset-shortcut") { recorder.apply(.default) }

        if args.contains("--show") || (args.contains("--debug-keys") && !args.contains("--no-show")) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.overlay.show() }
        }
        if let i = args.firstIndex(of: "--debug-keys"), i + 1 < args.count {
            runScript(args[i + 1].split(separator: " ").map(String.init), delay: 1.5)
        }
        // --debug-stream <sec>: open the camera stream without the panel (tests stream vs. sleep)
        if let i = args.firstIndex(of: "--debug-stream"), i + 1 < args.count, let secs = Double(args[i + 1]), let preview {
            preview.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + secs) { preview.stop() }
        }
        if let i = args.firstIndex(of: "--debug-focus-sweep"), i + 1 < args.count, let preview {
            FocusCheck.run(preview: preview, dir: URL(fileURLWithPath: args[i + 1])) { NSApp.terminate(nil) }
        }
        if let i = args.firstIndex(of: "--quit-after"), i + 1 < args.count, let s = Double(args[i + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { NSApp.terminate(nil) }
        }
    }

    func applicationWillTerminate(_ note: Notification) {
        overlay?.hide()
        controller?.stop(immediate: true)
        controller?.saveState("app quit", sync: true)
        Thread.sleep(forTimeInterval: 0.2)   // let the stop transfer go out
        Log.write("---- quit")
    }

    // MARK: menu

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "web.camera", accessibilityDescription: "OBSBOT camera")
        let menu = NSMenu()
        showItem = NSMenuItem(title: "Show Camera Controls", action: #selector(showOverlay), keyEquivalent: "")
        menu.addItem(showItem)
        menu.addItem(NSMenuItem(title: "Change Shortcut…", action: #selector(changeShortcut), keyEquivalent: ""))
        sleepItem = NSMenuItem(title: "Put Camera to Sleep", action: #selector(toggleSleep), keyEquivalent: "")
        menu.addItem(sleepItem)
        menu.addItem(NSMenuItem(title: "Restore Saved Camera Settings", action: #selector(reapply), keyEquivalent: ""))
        menu.addItem(.separator())
        invertItem = NSMenuItem(title: "Invert Pan Direction", action: #selector(toggleInvert), keyEquivalent: "")
        invertItem.state = overlay.model.invertPan ? .on : .off
        menu.addItem(invertItem)
        loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(loginItem)
        menu.addItem(NSMenuItem(title: "Show Log", action: #selector(showLog), keyEquivalent: ""))
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit OBSBOT Overlay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        for item in menu.items where item.action != nil { item.target = self }
        menu.addItem(quit)
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let c = overlay.model.cam
        sleepItem.title = c.connected && (!c.awake || c.userAsleep) ? "Wake Camera" : "Put Camera to Sleep"
        sleepItem.isEnabled = c.connected
    }

    @objc private func toggleSleep() { overlay.toggleSleep() }
    @objc private func changeShortcut() { overlay.hide(); recorder.open() }

    /// Show the current shortcut everywhere: menu item and panel hints.
    private func shortcutChanged(_ s: Shortcut) {
        showItem.keyEquivalent = s.menuKeyEquivalent
        showItem.keyEquivalentModifierMask = s.cocoaModifiers
        overlay.model.hotkeyLabel = s.display
    }

    @objc private func showOverlay() { overlay.show() }
    @objc private func reapply() { controller.reapplyNow() }
    @objc private func toggleInvert() {
        overlay.model.invertPan.toggle()
        invertItem.state = overlay.model.invertPan ? .on : .off
        Log.write("invert pan: \(overlay.model.invertPan)")
    }
    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            Log.write("open at login failed: \(error)")
            let a = NSAlert(); a.messageText = "Could not change Open at Login"; a.informativeText = error.localizedDescription; a.runModal()
        }
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        Log.write("open at login status: \(SMAppService.mainApp.status.rawValue)")
    }
    @objc private func showLog() { NSWorkspace.shared.open(URL(fileURLWithPath: Log.path)) }

    // MARK: debug script

    private func runScript(_ tokens: [String], delay: Double) {
        var t = delay
        let model = overlay.model
        func input(_ name: String) -> KeyInput {
            switch name {
            case "left": return KeyInput(key: .move(.left), id: "left")
            case "right": return KeyInput(key: .move(.right), id: "right")
            case "up": return KeyInput(key: .move(.up), id: "up")
            case "down": return KeyInput(key: .move(.down), id: "down")
            case "return": return KeyInput(key: .wake, id: "return")
            case "esc": return KeyInput(key: .close, id: "esc")
            default: return KeyInput.from(char: Character(name))
            }
        }
        for tok in tokens {
            let parts = tok.split(separator: ":", maxSplits: 1).map(String.init)
            let (op, arg) = (parts[0], parts.count > 1 ? parts[1] : "")
            if op == "wait" { t += (Double(arg) ?? 0) / 1000; continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                Log.write("debug-keys: \(tok)")
                switch op {
                case "down": model.keyDown(input(arg))
                case "up": model.keyUp(input(arg))
                case "tap": model.keyDown(input(arg)); model.keyUp(input(arg))
                case "scroll", "pscroll", "pinch":
                    // scroll:<lines> (mouse wheel), pscroll:<points> (trackpad), pinch:<magnification>
                    let v = Double(arg) ?? 0
                    if op == "pinch" {
                        model.debugMagnify(v)
                    } else if let cg = CGEvent(scrollWheelEvent2Source: nil, units: op == "scroll" ? .line : .pixel,
                                                wheelCount: 1, wheel1: Int32(v), wheel2: 0, wheel3: 0),
                              let e = NSEvent(cgEvent: cg) {
                        model.scroll(e)
                    }
                case "stick":
                    model.interactive = true   // debug: drive the stick even if the panel lost focus
                    if arg == "release" { model.joystickRelease() }
                    else { let v = arg.split(separator: ",").map { Double($0) ?? 0 }; model.joystick(x: v[0], y: v[1]) }
                case "aim":
                    model.interactive = true
                    let v = arg.split(separator: ",")
                    model.aim(userPan: Double(v[0]) ?? 0, tilt: Double(v[1]) ?? 0, final: v.count > 2)
                case "close": self?.overlay.hide()
                case "show": self?.overlay.show()
                default: break
                }
            }
            t += 0.05
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
