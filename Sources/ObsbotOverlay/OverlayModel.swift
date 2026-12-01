import AppKit
import Combine
import ObsbotKit

enum Dir: Hashable { case left, right, up, down }

/// One key event, independent of NSEvent so debug scripts can drive the same path.
struct KeyInput {
    enum Key: Hashable {
        case move(Dir), zoomIn, zoomOut, tracking, recentre, wake, sleepToggle, close,
             focusAuto, focusNearer, focusFarther, other
    }
    var key: Key
    var id: String      // what the key cap highlight matches (e.g. "h", "left", "+")
    var isRepeat = false
    var shift = false

    static func from(_ e: NSEvent) -> KeyInput? {
        if e.modifierFlags.contains(.command) || e.modifierFlags.contains(.control) { return nil }
        let shift = e.modifierFlags.contains(.shift)
        let rep = e.type == .keyDown && e.isARepeat
        switch e.keyCode {
        case 123: return KeyInput(key: .move(.left), id: "left", isRepeat: rep, shift: shift)
        case 124: return KeyInput(key: .move(.right), id: "right", isRepeat: rep, shift: shift)
        case 125: return KeyInput(key: .move(.down), id: "down", isRepeat: rep, shift: shift)
        case 126: return KeyInput(key: .move(.up), id: "up", isRepeat: rep, shift: shift)
        case 53: return KeyInput(key: .close, id: "esc", isRepeat: rep)
        case 36, 76: return KeyInput(key: .wake, id: "return", isRepeat: rep)
        case 69: return KeyInput(key: .zoomIn, id: "+", isRepeat: rep)    // keypad +
        case 78: return KeyInput(key: .zoomOut, id: "-", isRepeat: rep)   // keypad -
        default: break
        }
        guard let c = e.charactersIgnoringModifiers?.lowercased().first else { return nil }
        return from(char: c, isRepeat: rep, shift: shift)
    }

    static func from(char c: Character, isRepeat: Bool = false, shift: Bool = false) -> KeyInput {
        switch c {
        case "h": return KeyInput(key: .move(.left), id: "h", isRepeat: isRepeat, shift: shift)
        case "l": return KeyInput(key: .move(.right), id: "l", isRepeat: isRepeat, shift: shift)
        case "j": return KeyInput(key: .move(.down), id: "j", isRepeat: isRepeat, shift: shift)
        case "k": return KeyInput(key: .move(.up), id: "k", isRepeat: isRepeat, shift: shift)
        case "+", "=": return KeyInput(key: .zoomIn, id: "+", isRepeat: isRepeat)
        case "i": return KeyInput(key: .zoomIn, id: "i", isRepeat: isRepeat)
        case "-", "_": return KeyInput(key: .zoomOut, id: "-", isRepeat: isRepeat)
        case "o": return KeyInput(key: .zoomOut, id: "o", isRepeat: isRepeat)
        case "f": return KeyInput(key: .tracking, id: "f", isRepeat: isRepeat)
        case "c": return KeyInput(key: .recentre, id: "c", isRepeat: isRepeat)
        case "a": return KeyInput(key: .focusAuto, id: "a", isRepeat: isRepeat)
        case "n": return KeyInput(key: .focusNearer, id: "n", isRepeat: isRepeat)
        case "m": return KeyInput(key: .focusFarther, id: "m", isRepeat: isRepeat)
        case "s": return KeyInput(key: .sleepToggle, id: "s", isRepeat: isRepeat)
        default: return KeyInput(key: .other, id: String(c), isRepeat: isRepeat)
        }
    }
}

enum PreviewStatus: Equatable { case disabled, off, starting, running, denied, unavailable(String) }

/// Everything the SwiftUI overlay renders, plus the key handling that drives the camera.
final class OverlayModel: ObservableObject {
    @Published var cam = CameraState()
    @Published var heldKeys: Set<String> = []   // key ids currently held (move keys)
    @Published var pulses: Set<String> = []     // key ids flashed briefly on press
    @Published var flash: (text: String, warn: Bool)?
    @Published var preview: PreviewStatus = .off
    @Published var hotkeyLabel = Shortcut.load().display   // updated whenever the shortcut changes
    @Published var invertPan: Bool { didSet { UserDefaults.standard.set(invertPan, forKey: "invertPanDirection") } }

    let controller: CameraController
    let previewSource: CameraPreview?
    var onClose: (() -> Void)?
    var onSleepToggle: (() -> Void)?

    private var heldDirs: [String: Dir] = [:]   // key id -> direction
    private var shiftDown = false
    private var lastMessageID = 0
    private var flashWork: DispatchWorkItem?

    init(controller: CameraController, preview: CameraPreview?) {
        self.controller = controller
        self.previewSource = preview
        // v1 assumed UVC +pan = toward the user's left and the user had to invert it, so the
        // default is now the other way. Carry an old setting over (old "on" = new default).
        let d = UserDefaults.standard
        if let old = d.object(forKey: "invertPan") as? Bool {
            d.set(!old, forKey: "invertPanDirection"); d.removeObject(forKey: "invertPan")
        }
        self.invertPan = d.bool(forKey: "invertPanDirection")
        if preview == nil { self.preview = .disabled }
        preview?.onState = { [weak self] s in
            guard let self, self.preview != .disabled else { return }
            switch s {
            case .off: self.preview = .off
            case .starting: self.preview = .starting
            case .running: self.preview = .running
            case .denied: self.preview = .denied
            case .unavailable(let why): self.preview = .unavailable(why)
            }
        }
    }

    func update(_ s: CameraState) {
        cam = s
        if s.messageID != lastMessageID, let m = s.message {
            lastMessageID = s.messageID
            show(m, warn: m.hasPrefix("No camera") || m.hasPrefix("USB") || m.hasPrefix("Camera did not"))
        }
    }

    var ready: Bool { cam.connected && cam.awake && !cam.waking }

    /// Pan in the user's frame: positive = toward the right of a person sitting in front of
    /// the camera (= right side of the mirrored preview). On the Tiny SE, +UVC pan turns the
    /// camera toward the user's right (confirmed by the user flipping the v1 default), so
    /// user-right = +UVC pan. `invertPan` flips it.
    var userPanSign: Double { invertPan ? -1 : 1 }
    var userPan: Double { cam.pan * userPanSign }

    func show(_ text: String, warn: Bool = false, seconds: Double = 1.8) {
        flash = (text, warn)
        flashWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.flash = nil }
        flashWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    private func pulse(_ id: String) {
        pulses.insert(id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in self?.pulses.remove(id) }
    }

    // MARK: keys

    func keyDown(_ k: KeyInput) {
        switch k.key {
        case .move(let d):
            if k.isRepeat || heldDirs[k.id] != nil { return }
            if !cam.connected { show("No camera connected", warn: true); return }
            heldDirs[k.id] = d
            heldKeys.insert(k.id)
            shiftDown = k.shift
            sendMove()
        case .zoomIn:
            pulse(k.id); controller.zoom(by: +1)
        case .zoomOut:
            pulse(k.id); controller.zoom(by: -1)
        case .tracking:
            guard !k.isRepeat else { return }
            pulse(k.id)
            if !cam.connected { show("No camera connected", warn: true); return }
            controller.toggleTracking()
        case .focusAuto:
            guard !k.isRepeat else { return }
            pulse(k.id)
            if !cam.connected { show("No camera connected", warn: true); return }
            controller.toggleFocusAuto()
        case .focusNearer, .focusFarther:
            pulse(k.id)
            if !cam.connected { show("No camera connected", warn: true); return }
            controller.focusStep(k.key == .focusNearer ? 1 : -1)
        case .recentre:
            guard !k.isRepeat else { return }
            pulse(k.id)
            controller.recentre()
        case .wake:
            guard !k.isRepeat else { return }
            pulse(k.id)
            if !cam.connected { show("No camera connected", warn: true) }
            else if cam.awake && !cam.userAsleep { show("Camera is already awake") }
            else { controller.wake() }
        case .sleepToggle:
            guard !k.isRepeat else { return }
            pulse(k.id)
            if !cam.connected { show("No camera connected", warn: true); return }
            onSleepToggle?()
        case .close:
            pulse(k.id)
            onClose?()
        case .other:
            break
        }
    }

    func keyUp(_ k: KeyInput) {
        guard case .move = k.key else { return }
        // Shift released while holding h -> keyUp arrives as "h" as well; ids are lowercase
        if heldDirs.removeValue(forKey: k.id) != nil {
            heldKeys.remove(k.id)
            sendMove()
        }
    }

    func shiftChanged(_ down: Bool) {
        guard down != shiftDown else { return }
        shiftDown = down
        if !heldDirs.isEmpty { sendMove() }
    }

    /// Release everything and make sure the gimbal stops (panel closing / losing focus).
    /// The move eases out rather than stopping dead.
    func releaseAll() {
        let wasHeld = !heldDirs.isEmpty
        heldDirs.removeAll()
        heldKeys.removeAll()
        joystickResetID &+= 1
        controller.stop()
        if wasHeld { Log.write("keys released by focus loss/close; easing to a stop") }
    }

    // MARK: scroll / pinch zoom

    private var scrollAccum = 0.0
    private var pinchAccum = 0.0
    private var lastScrollStep = Date.distantPast

    /// Mouse wheel or trackpad scroll over the panel. Away from you (wheel up, fingers up)
    /// zooms in, as in Maps and Photos, whatever the natural-scrolling setting.
    /// `defaults write local.obsbot-overlay invertScrollZoom -bool true` flips it.
    func scroll(_ e: NSEvent) {
        guard cam.connected else { return }
        if !e.momentumPhase.isEmpty { return }               // ignore trackpad momentum
        if e.phase == .began || e.phase == .mayBegin { scrollAccum = 0 }
        var away = e.isDirectionInvertedFromDevice ? -e.scrollingDeltaY : e.scrollingDeltaY
        if UserDefaults.standard.bool(forKey: "invertScrollZoom") { away = -away }
        if !e.hasPreciseScrollingDeltas {
            // mouse wheel: one notch = one step
            guard away != 0 else { return }
            stepZoom(away > 0 ? 1 : -1, minGap: 0.04)
            return
        }
        scrollAccum += away
        let threshold = 28.0                                  // points of trackpad travel per step
        while abs(scrollAccum) >= threshold {
            let dir = scrollAccum > 0 ? 1 : -1
            scrollAccum -= Double(dir) * threshold
            if !stepZoom(dir, minGap: 0.09) { scrollAccum = 0; break }
        }
    }

    /// Trackpad pinch: spread = zoom in.
    func magnify(_ e: NSEvent) {
        if e.phase == .began { pinchAccum = 0 }
        debugMagnify(e.magnification)
    }

    func debugMagnify(_ m: Double) {
        guard cam.connected else { return }
        pinchAccum += m
        let threshold = 0.12
        while abs(pinchAccum) >= threshold {
            let dir = pinchAccum > 0 ? 1 : -1
            pinchAccum -= Double(dir) * threshold
            if !stepZoom(dir, minGap: 0.09) { pinchAccum = 0; break }
        }
    }

    /// One zoom step, rate-limited so a fast swipe cannot fly from 1x to 4x.
    @discardableResult
    private func stepZoom(_ dir: Int, minGap: TimeInterval) -> Bool {
        let now = Date()
        guard now.timeIntervalSince(lastScrollStep) >= minGap else { return false }
        lastScrollStep = now
        pulse(dir > 0 ? "+" : "-")
        controller.zoom(by: dir)
        return true
    }

    /// Joystick deflection in the user's frame (x right, y up), magnitude <= 1.
    /// True only while the panel is on screen; late mouse events after closing are ignored,
    /// so a drag that outlives the panel can never restart the gimbal. Published so the
    /// view runs its countdown timeline only while the panel is shown.
    @Published var interactive = false

    func joystick(x: Double, y: Double) {
        guard interactive, cam.connected else { return }
        controller.joystick(x: x * userPanSign, y: y)
    }

    func joystickRelease() { controller.joystickRelease() }

    /// Bumped when everything is released, so the joystick view snaps back.
    @Published var joystickResetID = 0

    /// Mouse in the field: go to a position given in the user's frame (degrees).
    func aim(userPan: Double, tilt: Double, final: Bool) {
        guard interactive else { return }
        guard cam.connected else { if final { show("No camera connected", warn: true) }; return }
        controller.aim(pan: userPan * userPanSign, tilt: tilt, final: final)
    }

    var userAimTarget: (pan: Double, tilt: Double)? {
        cam.aimTarget.map { ($0.pan * userPanSign, $0.tilt) }
    }

    private func sendMove() {
        var x = 0, y = 0   // user frame: x right, y up
        for d in heldDirs.values {
            switch d { case .left: x -= 1; case .right: x += 1; case .up: y += 1; case .down: y -= 1 }
        }
        x = max(-1, min(1, x)); y = max(-1, min(1, y))
        if x == 0 && y == 0 { controller.stop(); return }
        let uvcPan = Int(Double(x) * userPanSign)
        controller.move(pan: uvcPan, tilt: y, fast: shiftDown)
    }
}
