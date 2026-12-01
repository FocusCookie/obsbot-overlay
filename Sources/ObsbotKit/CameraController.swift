import Foundation
import IOKit

/// What the UI shows. Published on the main queue.
public struct CameraState: Equatable, Sendable {
    public enum Nudge: Equatable, Sendable {
        case none
        case held                      // a move key is down; tracking is paused
        case paused(resumeAt: Date)    // keys released; tracking resumes at resumeAt
        case reacquiring(since: Date)  // tracking re-enabled, waiting for the camera to lock on
    }

    public var connected = false
    public var awake = false
    public var waking = false
    public var trackingActive = false   // the camera reports human tracking
    public var aiWorkMode: UInt8 = 0
    public var zoom = 0                 // 0...12
    public var pan = 0.0, tilt = 0.0    // degrees, UVC convention (+pan clockwise from above, +tilt up)
    public var moving = false
    public var nudge: Nudge = .none
    public var desiredTracking = false
    public var desiredZoom = 0
    public var noFaceHint = false       // tracking wanted, but the camera has not locked on
    public var userAsleep = false       // the user put the camera to sleep; only an explicit wake undoes it
    public var aimTarget: AimTarget? = nil  // commanded absolute position while/after dragging (UVC degrees)
    public var focusAuto = true
    public var focus = 0                // 0...100; higher = nearer (measured). In auto mode: last written value, not live
    public var message: String? = nil   // transient one-liner for the panel
    public var messageID = 0
    public init() {}
}

public struct AimTarget: Equatable, Sendable {
    public var pan: Double, tilt: Double
    public init(pan: Double, tilt: Double) { self.pan = pan; self.tilt = tilt }
}

/// Remembered user choices that are re-applied whenever the camera (re)appears.
public protocol CameraPreferences: AnyObject {
    var tracking: Bool { get set }
    var zoom: Int { get set }
    /// false until something has been remembered; then the camera's current state is adopted
    /// instead of being overwritten with defaults.
    var hasRemembered: Bool { get set }
    var focusAuto: Bool { get set }
    var focus: Int { get set }
    /// Last known gimbal position (UVC degrees), or nil if none was saved yet.
    var position: AimTarget? { get set }
}

extension CameraPreferences {
    public var focusAuto: Bool { get { true } set {} }
    public var focus: Int { get { 0 } set {} }
    public var position: AimTarget? { get { nil } set {} }
}

public final class UserDefaultsPreferences: CameraPreferences {
    private let d: UserDefaults
    public init(_ d: UserDefaults = .standard) { self.d = d }
    public var tracking: Bool {
        get { d.bool(forKey: "rememberedTracking") }
        set { d.set(newValue, forKey: "rememberedTracking") }
    }
    public var zoom: Int {
        get { Obsbot.zoomRange.clamp(d.integer(forKey: "rememberedZoom")) }
        set { d.set(Obsbot.zoomRange.clamp(newValue), forKey: "rememberedZoom") }
    }
    public var hasRemembered: Bool {
        get { d.bool(forKey: "hasRemembered") }
        set { d.set(newValue, forKey: "hasRemembered") }
    }
    public var focusAuto: Bool {
        get { d.object(forKey: "rememberedFocusAuto") as? Bool ?? true }
        set { d.set(newValue, forKey: "rememberedFocusAuto") }
    }
    public var focus: Int {
        get { max(0, min(100, d.integer(forKey: "rememberedFocus"))) }
        set { d.set(max(0, min(100, newValue)), forKey: "rememberedFocus") }
    }
    public var position: AimTarget? {
        get {
            guard d.object(forKey: "rememberedPan") != nil else { return nil }
            return AimTarget(pan: d.double(forKey: "rememberedPan"), tilt: d.double(forKey: "rememberedTilt"))
        }
        set {
            if let p = newValue { d.set(p.pan, forKey: "rememberedPan"); d.set(p.tilt, forKey: "rememberedTilt") }
            else { d.removeObject(forKey: "rememberedPan"); d.removeObject(forKey: "rememberedTilt") }
        }
    }
}

/// Owns the USB device, watches attach/detach, polls state, re-applies the remembered
/// tracking + zoom, and runs user commands. All USB work happens on `queue`.
public final class CameraController {
    public var onChange: ((CameraState) -> Void)?

    public struct Tuning {
        // Key movement (vendor gimbal speed command, deg/s, re-sent every motionTick while moving).
        // speed = cruise * smoothstep(s); s ramps 0->1 over rampUp while held, 1->0 over rampDown.
        public var cruise = 40.0            // deg/s at 1.0x zoom
        public var fastCruise = 100.0       // with shift
        public var minCruise = 12.0         // never slower than this at high zoom
        public var startFraction = 0.10     // speed starts at 10 % of cruise, then eases up
        public var rampUp: TimeInterval = 0.40
        public var rampDown: TimeInterval = 0.25   // from full cruise; shorter from lower speeds
        public var minPulse: TimeInterval = 0.18   // a tap acts as if held this long
        public var motionTick: TimeInterval = 0.03
        // The gimbal mangles speed commands that arrive closer than ~50 ms apart (measured: sent
        // every 30 ms it runs at about half speed, and slowing-down sequences come out as bursts).
        // So the 30 ms loop computes the curve, but a new speed goes out at most this often.
        public var minSendInterval: TimeInterval = 0.08
        // Joystick: speed = maxSpeed * ((d - deadZone) / (1 - deadZone))^exponent, d = deflection 0...1,
        // maxSpeed = fastCruise / zoom ratio (floor minCruise). Half deflection ~ 0.19 of max.
        public var joystickDeadZone = 0.08
        public var joystickExponent = 2.4
        public var joystickMax = 70.0        // deg/s at full deflection, 1.0x zoom
        // Grid aiming: velocity control toward the target, speed = gain * error, capped at
        // aimCruise / zoom ratio, then one absolute SET to land exactly.
        public var aimCruise = 40.0          // deg/s at 1.0x (same as the key cruise)
        public var aimDecel = 60.0           // deg/s^2: braking into the target (sqrt(2 a d) profile)
        public var aimTimeout: TimeInterval = 25   // a full sweep at 4x zoom takes ~11 s
        // Smoothing shared by joystick and aiming: acceleration limit, then a low-pass.
        public var analogAccel = 120.0       // deg/s^2 when speeding up
        public var analogDecel = 600.0       // deg/s^2 when slowing down or reversing (stop ~0.1 s)
        public var analogSmoothing = 0.05    // s, low-pass time constant
        public var nudgeResumeDelay: TimeInterval = 2.0
        public var recentreResumeDelay: TimeInterval = 3.0
        public var attachSettle: TimeInterval = 1.5
        public var wakeSettle: TimeInterval = 2.0     // the gimbal unfolds for ~2 s after waking
        public var restoreWindow: TimeInterval = 15
        public var trackingRetryInterval: TimeInterval = 4
        public var reacquireTimeout: TimeInterval = 6
        public var slowPoll: TimeInterval = 2.0
        public var fastPoll: TimeInterval = 0.15
        public init() {}
    }
    public var tuning = Tuning()

    private let queue = DispatchQueue(label: "obsbot.usb", qos: .userInitiated)
    private let prefs: CameraPreferences
    private var device: ObsbotDevice?
    private var pendingService: io_service_t = 0
    private var notifyPort: IONotificationPortRef?
    private var addedIter: io_iterator_t = 0
    private var removedIter: io_iterator_t = 0
    private var timer: DispatchSourceTimer?
    private var timerInterval: TimeInterval?   // what the poll timer is armed at; nil = idle

    private var state = CameraState()
    private var lastPublished: CameraState?
    private var lastPoll = Date.distantPast
    private var fastPollingRequested = false
    private var consecutiveErrors = 0

    // restore bookkeeping
    private var restorePending = false
    private var restoreReason = ""
    private var restoreNotBefore = Date.distantPast
    private var restoreDeadline: Date?
    private var lastZoomWrite = Date.distantPast
    private var lastZoomRequest = Date.distantPast
    private var lastTrackingWrite = Date.distantPast
    private var wakeRequestedAt: Date?
    private var awaitingAwake: [() -> Void] = []
    private var trackingWantedSince = Date.distantPast
    private var moveIntent: (pan: Int, tilt: Int, fast: Bool) = (0, 0, false)

    // eased key motion
    private struct Axis {
        var dir = 0            // -1, 0, +1 (UVC sense: +pan clockwise from above, +tilt up)
        var held = false
        var holdUntil = Date.distantPast
        var pendingDir = 0     // reversal requested while still moving the other way
        var s = 0.0            // ramp-up position 0...1 while held
        var v = 0.0            // current speed magnitude, deg/s
        var vRelease = 0.0     // speed when the key was let go
        var r = 0.0            // ramp-down position 1...0 after release
        var decayTime = 0.0
        var releasing = false
    }
    private var axisPan = Axis(), axisTilt = Axis()
    private var fastMove = false
    private var motionTimer: DispatchSourceTimer?
    private var lastMotionTick = Date()
    private var lastSentSpeed: (yaw: Float, pitch: Float) = (0, 0)
    private var lastSpeedSendAt = Date.distantPast
    private var motionStartedAt = Date()
    private var motionStartPan = 0.0, motionStartTilt = 0.0

    // analog control (joystick and grid aiming); UVC sense: +pan clockwise from above, +tilt up
    private var joystickVec: (x: Double, y: Double) = (0, 0)
    private var joystickActive = false
    private var aimActive = false
    private var aimReleased = false
    private var aimStartedAt = Date.distantPast
    private var aimPending = false   // requested, waiting for the camera to wake
    private var aimPred: (pan: Double, tilt: Double) = (0, 0)   // dead-reckoned position while aiming
    private var analogV: (pan: Double, tilt: Double) = (0, 0)   // after the acceleration limit
    private var analogF: (pan: Double, tilt: Double) = (0, 0)   // after the low-pass: what is sent
    private var trace: [String] = []   // per-tick record of an analog move, written to the log at the end

    // user sleep
    private var sleepRequestedAt = Date.distantPast

    // focus + position memory
    private var lastFocusRequest = Date.distantPast
    private var awakeSince = Date.distantPast
    private var positionRestoreIssued = false
    private var restoredOnceSinceAttach = false   // no position capture before the first restore
    private var lastCaptureCandidate: AimTarget?

    public init(preferences: CameraPreferences = UserDefaultsPreferences()) {
        prefs = preferences
        // Optional overrides for tuning on the device: defaults write local.obsbot-overlay tuning.<name> -float <v>
        let d = UserDefaults.standard
        func o(_ k: String, _ v: inout Double) { if d.object(forKey: "tuning." + k) != nil { v = d.double(forKey: "tuning." + k); Log.write("tuning override \(k) = \(v)") } }
        o("analogAccel", &tuning.analogAccel); o("analogDecel", &tuning.analogDecel); o("analogSmoothing", &tuning.analogSmoothing)
        o("fastCruise", &tuning.fastCruise); o("aimCruise", &tuning.aimCruise); o("aimDecel", &tuning.aimDecel); o("joystickExponent", &tuning.joystickExponent); o("joystickMax", &tuning.joystickMax)
        state.desiredTracking = prefs.tracking
        state.desiredZoom = prefs.zoom
        state.focusAuto = prefs.focusAuto
        state.focus = prefs.focus
    }

    // MARK: lifecycle

    public func start() {
        queue.async { [self] in
            Log.write("controller start; remembered tracking=\(prefs.tracking) zoom=\(prefs.zoom)")
            // Created idle; rearmPoll() arms it at the interval actually needed.
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .distantFuture, repeating: .never)
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
            startMonitoring()
        }
    }

    /// Poll fast while the overlay is visible.
    public func setFastPolling(_ on: Bool) { queue.async { self.fastPollingRequested = on; self.rearmPoll() } }

    // MARK: user commands (thread-safe)

    /// Start, change or end a continuous eased move. pan/tilt in -1...1 (UVC sense). (0,0) = release.
    public func move(pan: Int, tilt: Int, fast: Bool = false) {
        queue.async { [self] in
            moveIntent = (pan, tilt, fast)
            fastMove = fast
            if pan == 0 && tilt == 0 { release(&axisPan); release(&axisTilt); return }
            whenAwake { [self] in
                // A queued move (camera was asleep) uses the intent at the time it runs:
                // if the key was released while the camera woke, nothing happens.
                let (p, t, f) = moveIntent
                guard device != nil, p != 0 || t != 0 else { return }
                fastMove = f
                beginNudge()
                state.aimTarget = nil
                press(&axisPan, p); press(&axisTilt, t)
                startMotion()
            }
        }
    }

    /// Release held keys; the move eases out. `immediate` stops dead (app quitting).
    public func stop(immediate: Bool = false) {
        queue.async { [self] in
            moveIntent = (0, 0, false)
            release(&axisPan); release(&axisTilt)
            joystickActive = false; joystickVec = (0, 0)
            if aimActive || state.aimTarget != nil { aimActive = false; state.aimTarget = nil; publish() }
            if immediate {
                axisPan = Axis(); axisTilt = Axis()
                analogV = (0, 0); analogF = (0, 0)
                endMotion()
                try? device?.gimbalSpeed(yaw: 0, pitch: 0)
            }
        }
    }

    /// Drag/click in the field: travel to an absolute position (UVC degrees) at a limited,
    /// eased speed, then land with one absolute SET.
    public func aim(pan: Double, tilt: Double, final: Bool) {
        queue.async { [self] in
            let t = AimTarget(pan: max(-130, min(130, pan)), tilt: max(-90, min(90, tilt)))
            state.aimTarget = t
            if final { aimReleased = true }
            else if !aimActive { aimReleased = false }
            aimPending = true
            whenAwake { [self] in
                aimPending = false
                guard state.aimTarget != nil, device != nil else { return }
                if axisPan.dir != 0 || axisTilt.dir != 0 { axisPan = Axis(); axisTilt = Axis() }
                joystickActive = false
                beginNudge()
                if !aimActive {
                    if let pt = try? device?.panTilt() { state.pan = pt.pan; state.tilt = pt.tilt }
                    aimPred = (state.pan, state.tilt)
                }
                if !aimActive { aimStartedAt = Date(); Log.write(String(format: "aim start -> pan %.0f tilt %.0f (from %.0f, %.0f)", t.pan, t.tilt, state.pan, state.tilt)) }
                aimActive = true
                startMotion()
                publish()
            }
            publish()
        }
    }

    /// Joystick deflection in UVC sense, |(x, y)| <= 1. Call repeatedly while dragging.
    public func joystick(x: Double, y: Double) {
        queue.async { [self] in
            let m = hypot(x, y)
            joystickVec = m > 1 ? (x / m, y / m) : (x, y)
            if joystickActive { return }   // already running: the motion tick reads joystickVec
            whenAwake { [self] in
                guard device != nil else { return }
                if axisPan.dir != 0 || axisTilt.dir != 0 { axisPan = Axis(); axisTilt = Axis() }
                aimActive = false; state.aimTarget = nil
                beginNudge()
                joystickActive = true
                Log.write(String(format: "joystick grab at (%.2f, %.2f)", joystickVec.x, joystickVec.y))
                startMotion()
                publish()
            }
        }
    }

    /// Knob let go: the gimbal eases to a stop.
    public func joystickRelease() {
        queue.async { [self] in
            guard joystickActive || joystickVec != (0, 0) else { return }
            joystickActive = false
            joystickVec = (0, 0)
            Log.write("joystick release")
        }
    }

    public func recentre() { aim(pan: 0, tilt: 0, final: true); queue.async { self.flash("Recentring") } }

    public func toggleTracking() {
        queue.async { [self] in
            let want = !state.desiredTracking
            if !prefs.hasRemembered { prefs.zoom = state.zoom }
            prefs.tracking = want
            prefs.hasRemembered = true
            state.desiredTracking = want
            state.nudge = .none
            state.noFaceHint = false
            trackingWantedSince = Date()
            Log.write("user: tracking -> \(want)")
            whenAwake { [self] in
                guard let dev = device else { return }
                do {
                    try dev.setTracking(want); lastTrackingWrite = Date()
                    flash(want ? "Face tracking on — camera steers itself" : "Face tracking off")
                } catch { fail("tracking", error) }
                publish()
            }
            publish()
        }
    }

    public func zoom(by delta: Int) {
        queue.async { [self] in
            // Steps in quick succession build on the last requested zoom (the camera is still
            // ramping); after a pause, on what the camera reports (AI may have zoomed itself).
            let recent = Date().timeIntervalSince(lastZoomRequest) < 2
            let base = (!state.awake || recent) ? state.desiredZoom : state.zoom
            lastZoomRequest = Date()
            let target = Obsbot.zoomRange.clamp(base + delta)
            if !prefs.hasRemembered { prefs.tracking = state.desiredTracking }
            prefs.zoom = target
            prefs.hasRemembered = true
            state.desiredZoom = target
            whenAwake { [self] in
                do { try device?.setZoom(target); lastZoomWrite = Date(); Log.write("zoom -> \(target)") } catch { fail("zoom", error) }
                if target == Obsbot.zoomRange.upperBound && delta > 0 { flash("Max zoom 4.0×") }
                publish()
            }
            publish()
        }
    }

    /// Explicit wake (Return, `s` while asleep, menu). Also ends a user-requested sleep.
    public func wake() {
        queue.async { [self] in
            if state.userAsleep { Log.write("user: wake (ends user sleep)") }
            state.userAsleep = false
            whenAwake {}
            publish()
        }
    }

    /// Put the camera to sleep (gimbal stows). Stays asleep until an explicit wake.
    public func sleep() {
        queue.async { [self] in
            guard let dev = device else { flash("No camera connected"); publish(); return }
            captureState(force: true)
            Log.write("saved (sleep): position=\(prefs.position.map { String(format: "%.0f,%.0f", $0.pan, $0.tilt) } ?? "none") focus=\(prefs.focusAuto ? "auto" : "\(prefs.focus)")")
            axisPan = Axis(); axisTilt = Axis()
            joystickActive = false; aimActive = false; analogV = (0, 0); analogF = (0, 0)
            endMotion()
            state.aimTarget = nil
            awaitingAwake.removeAll(); wakeRequestedAt = nil; state.waking = false
            if state.nudge != .none { state.nudge = .none }
            do {
                try dev.sleep()
                state.userAsleep = true
                sleepRequestedAt = Date()
                Log.write("user: sleep sent")
                flash("Camera asleep — press s or ↩ to wake")
                verifySleep(attempt: 1)
            } catch { fail("sleep", error) }
            publish()
        }
    }

    /// The camera ignores sleep while any app streams from it. Check, retry once, then explain.
    private func verifySleep(attempt: Int) {
        queue.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.state.userAsleep, let dev = self.device else { return }
            guard let st = try? dev.status() else { return }
            if !st.awake { Log.write("sleep confirmed"); return }
            if attempt == 1 {
                Log.write("camera still awake 2.5 s after sleep; sending again")
                try? dev.sleep()
                self.sleepRequestedAt = Date()
                self.verifySleep(attempt: 2)
            } else {
                Log.write("camera refused to sleep (another app is probably using it)")
                self.state.userAsleep = false
                self.flash("Camera stays awake while another app uses it")
                self.publish()
            }
        }
    }

    public func toggleSleep() {
        queue.async { [self] in
            if state.userAsleep || !state.awake { wake() } else { sleep() }
        }
    }

    // MARK: focus

    public func toggleFocusAuto() {
        queue.async { [self] in
            let want = !state.focusAuto
            prefs.focusAuto = want
            if !want { prefs.focus = state.focus }   // manual starts where the lens is said to be
            Log.write("user: autofocus -> \(want)")
            whenAwake { [self] in
                do {
                    try device?.setFocusAuto(want)
                    if !want { try device?.setFocus(prefs.focus) }
                    state.focusAuto = want
                    flash(want ? "Autofocus on" : "Manual focus — n nearer, m farther")
                } catch { fail("focus", error) }
                publish()
            }
        }
    }

    /// Manual focus step; switches autofocus off first. Positive = nearer.
    public func focusStep(_ delta: Int) {
        queue.async { [self] in
            // quick repeats build on our last target; otherwise on what the camera reports
            let recent = Date().timeIntervalSince(lastFocusRequest) < 2
            let base = recent ? prefs.focus : state.focus
            lastFocusRequest = Date()
            let target = max(0, min(100, base + delta))
            prefs.focusAuto = false
            prefs.focus = target
            whenAwake { [self] in
                do {
                    if state.focusAuto { try device?.setFocusAuto(false); state.focusAuto = false }
                    try device?.setFocus(target)
                    state.focus = target
                } catch { fail("focus", error) }
                publish()
            }
            state.focus = target
            publish()
        }
    }

    /// Save the current camera state now (overlay closed, sleep, quit).
    public func saveState(_ reason: String, sync: Bool = false) {
        let work = { [self] in
            captureState(force: true)
            Log.write("saved (\(reason)): tracking=\(prefs.tracking) zoom=\(prefs.zoom) focus=\(prefs.focusAuto ? "auto" : "\(prefs.focus)") position=\(prefs.position.map { String(format: "%.0f,%.0f", $0.pan, $0.tilt) } ?? "none")")
        }
        if sync { queue.sync(execute: work) } else { queue.async(execute: work) }
    }

    /// Re-apply remembered settings now (menu item / debugging).
    public func reapplyNow() { queue.async { self.scheduleRestore("manual") } }

    // MARK: motion internals

    private func beginNudge() {
        guard state.desiredTracking || state.trackingActive, let dev = device else { return }
        switch state.nudge {
        case .none, .reacquiring:
            Log.write("nudge: pausing tracking for manual control")
            try? dev.setTracking(false); lastTrackingWrite = Date()
        case .held, .paused:
            break   // already off: no write, so rapid taps do not toggle tracking
        }
        state.nudge = .held
    }

    private func press(_ a: inout Axis, _ dir: Int) {
        let now = Date()
        if dir == 0 { release(&a); return }
        if a.dir == dir || a.v == 0 {
            if a.dir != dir || !a.held { a.holdUntil = now.addingTimeInterval(tuning.minPulse) }
            if a.dir != dir { a.s = 0 }
            a.dir = dir; a.held = true; a.pendingDir = 0
        } else {
            a.pendingDir = dir; a.held = false   // ease out first, then reverse
        }
    }

    private func release(_ a: inout Axis) { a.held = false; a.pendingDir = 0 }

    private func smoothstep(_ x: Double) -> Double { let c = max(0, min(1, x)); return c * c * (3 - 2 * c) }

    private func startMotion() {
        guard motionTimer == nil else { return }
        lastMotionTick = Date()
        motionStartedAt = lastMotionTick
        motionStartPan = state.pan; motionStartTilt = state.tilt
        state.moving = true
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: tuning.motionTick)
        t.setEventHandler { [weak self] in self?.motionTick() }
        t.resume()
        motionTimer = t
        publish()
    }

    private func motionTick() {
        let now = Date()
        let dt = min(0.1, now.timeIntervalSince(lastMotionTick))
        lastMotionTick = now
        let zr = Obsbot.zoomRatio(state.zoom)
        let cruise = max(tuning.minCruise, (fastMove ? tuning.fastCruise : tuning.cruise) / zr)
        func step(_ a: inout Axis) {
            if a.pendingDir != 0 && a.v == 0 {
                a.dir = a.pendingDir; a.pendingDir = 0; a.held = true; a.s = 0; a.releasing = false
                a.holdUntil = now.addingTimeInterval(tuning.minPulse)
            }
            guard a.dir != 0 else { return }
            let holding = a.held || now < a.holdUntil
            if holding {
                // ease in: start gently at startFraction, smoothstep up to cruise over rampUp
                a.releasing = false
                a.s = min(1, a.s + dt / tuning.rampUp)
                a.v = cruise * (tuning.startFraction + (1 - tuning.startFraction) * smoothstep(a.s))
            } else {
                // ease out from whatever speed we had, faster from low speeds
                if !a.releasing {
                    a.releasing = true; a.vRelease = a.v; a.r = 1
                    a.decayTime = max(0.08, tuning.rampDown * min(1, a.v / cruise))
                }
                a.r = max(0, a.r - dt / a.decayTime)
                a.v = a.vRelease * smoothstep(a.r)
                if a.r == 0 { a.v = 0; a.s = 0; a.releasing = false; if a.pendingDir == 0 { a.dir = 0 } }
            }
        }
        step(&axisPan); step(&axisTilt)

        // analog target velocity: joystick or travel toward the aim target
        var target = (pan: 0.0, tilt: 0.0)
        if joystickActive {
            let (x, y) = joystickVec
            let d = min(1, hypot(x, y))
            if d > tuning.joystickDeadZone {
                let e = (d - tuning.joystickDeadZone) / (1 - tuning.joystickDeadZone)
                let maxV = max(tuning.minCruise, tuning.joystickMax / zr)
                let sp = maxV * pow(e, tuning.joystickExponent)
                target = (x / d * sp, y / d * sp)
            }
        } else if aimActive, let t = state.aimTarget {
            // Open-loop profile on our own predicted position. The readback lags ~0.2 s, and
            // steering on it oscillated (tilt swung -86..+86 at 1x). The gimbal follows speed
            // commands closely, so integrating what we sent is a stable estimate; the final
            // absolute SET removes any drift.
            if let pt = try? device?.panTilt() { state.pan = pt.pan; state.tilt = pt.tilt }
            // integrate what the gimbal was actually told (sends are throttled)
            aimPred.pan += Double(lastSentSpeed.yaw) * dt; aimPred.tilt += Double(lastSentSpeed.pitch) * dt
            let ep = t.pan - aimPred.pan, et = t.tilt - aimPred.tilt
            let dist = hypot(ep, et)
            let speedNow = hypot(analogF.pan, analogF.tilt)
            if (dist <= 0.5 && speedNow < 3) || now.timeIntervalSince(aimStartedAt) > tuning.aimTimeout {
                finishAim(t)
                return
            }
            // fastest speed that can still stop in time (v^2 = 2 a d), capped at the cruise speed
            let maxV = max(tuning.minCruise, tuning.aimCruise / zr)
            let sp = min(maxV, sqrt(2 * tuning.aimDecel * dist))
            target = dist > 0 ? (ep / dist * sp, et / dist * sp) : (0, 0)
        }
        // acceleration limit, then low-pass: smooth starts, changes and stops
        func approach(_ v: Double, _ t: Double) -> Double {
            // speeding up (same sign, larger magnitude) is gentle; slowing down / reversing is quick
            let speedingUp = t * v >= 0 && abs(t) > abs(v)
            let a = (speedingUp ? tuning.analogAccel : tuning.analogDecel) * dt
            return v + max(-a, min(a, t - v))
        }
        analogV = (approach(analogV.pan, target.pan), approach(analogV.tilt, target.tilt))
        let k = min(1, dt / tuning.analogSmoothing)
        analogF = (analogF.pan + (analogV.pan - analogF.pan) * k, analogF.tilt + (analogV.tilt - analogF.tilt) * k)
        let analogIdle = !joystickActive && !aimActive && abs(analogF.pan) < 0.3 && abs(analogF.tilt) < 0.3
        if analogIdle { analogV = (0, 0); analogF = (0, 0) }

        let vPan = Float(Double(axisPan.dir) * axisPan.v + analogF.pan)
        let vTilt = Float(Double(axisTilt.dir) * axisTilt.v + analogF.tilt)
        if joystickActive || aimActive || !analogIdle {
            if !aimActive, let pt = try? device?.panTilt() { state.pan = pt.pan; state.tilt = pt.tilt }
            trace.append(String(format: "+%.2f stick=(%.2f,%.2f) target=(%.1f,%.1f) want=(%.1f,%.1f) sent=(%.1f,%.1f) pos=(%.0f,%.0f)",
                                now.timeIntervalSince(motionStartedAt), joystickActive ? joystickVec.x : 0, joystickActive ? joystickVec.y : 0,
                                target.pan, target.tilt, vPan, vTilt, lastSentSpeed.yaw, lastSentSpeed.pitch, state.pan, state.tilt))
        }
        if axisPan.dir == 0 && axisTilt.dir == 0 && analogIdle {
            endMotion()
            return
        }
        if (abs(vPan - lastSentSpeed.yaw) > 0.05 || abs(vTilt - lastSentSpeed.pitch) > 0.05)
            && now.timeIntervalSince(lastSpeedSendAt) >= tuning.minSendInterval {
            do {
                try device?.gimbalSpeed(yaw: vPan, pitch: -vTilt)   // vendor: +pitch = down
                lastSentSpeed = (vPan, vTilt)
                lastSpeedSendAt = now
            } catch { fail("move", error); axisPan = Axis(); axisTilt = Axis(); endMotion() }
        }
    }

    private func endMotion(sendStop: Bool = true) {
        let wasMoving = motionTimer != nil
        motionTimer?.cancel(); motionTimer = nil
        if wasMoving && sendStop, let dev = device {
            waitForSendSlot()
            try? dev.gimbalSpeed(yaw: 0, pitch: 0)
            lastSpeedSendAt = Date()
            // No UVC relative stop here: it cancels an absolute landing that is still running
            // (measured: stopped 2 deg short), and a cancelled absolute target is the prime
            // suspect for the gimbal later running off on its own.
        }
        lastSentSpeed = (0, 0)
        if !trace.isEmpty {
            // every 2nd tick (~60 ms) plus the last one; enough to see what was commanded vs. where it went
            let lines = trace.enumerated().filter { $0.offset % 2 == 0 || $0.offset == trace.count - 1 }.map { $0.element }
            Log.write("analog trace (\(trace.count) ticks):\n    " + lines.joined(separator: "\n    "))
            trace.removeAll()
            watchAfterStop()
        }
        if wasMoving {
            let pt = try? device?.panTilt()
            Log.write(String(format: "move %.2f s: pan %.0f -> %.0f, tilt %.0f -> %.0f (still coasting)",
                             Date().timeIntervalSince(motionStartedAt), motionStartPan, pt?.pan ?? .nan, motionStartTilt, pt?.tilt ?? .nan))
        }
        state.moving = false
        if state.nudge == .held && state.aimTarget == nil {
            state.nudge = .paused(resumeAt: Date().addingTimeInterval(tuning.nudgeResumeDelay))
        }
        publish()
    }

    /// Arrived (or timed out): stop the velocity move and land exactly with one absolute SET.
    /// After a stop, check that the gimbal stays put. A move of more than a few degrees with no
    /// command from us is logged loudly, with the position trail, so it can be diagnosed.
    private func watchAfterStop() {
        guard let start = try? device?.panTilt() else { return }
        var trail: [String] = []
        var settled = start
        func check(_ delay: Double) {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, let pt = try? self.device?.panTilt() else { return }
                trail.append(String(format: "+%.1fs (%.0f,%.0f)", delay, pt.pan, pt.tilt))
                if delay <= 0.4 { settled = pt; return }   // normal coasting
                if self.motionTimer == nil, abs(pt.pan - settled.pan) > 4 || abs(pt.tilt - settled.tilt) > 4 {
                    Log.write("UNCOMMANDED MOVE after stop: " + trail.joined(separator: " ") + String(format: " (stopped near %.0f,%.0f)", settled.pan, settled.tilt))
                }
            }
        }
        for d in [0.2, 0.4, 0.8, 1.2, 1.8, 2.5, 3.5] { check(d) }
    }

    /// Block the USB queue briefly so a stop is never sent too soon after the last speed.
    private func waitForSendSlot() {
        let wait = tuning.minSendInterval - Date().timeIntervalSince(lastSpeedSendAt)
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
    }

    private func finishAim(_ t: AimTarget) {
        aimActive = false
        analogV = (0, 0); analogF = (0, 0)
        waitForSendSlot()
        try? device?.gimbalSpeed(yaw: 0, pitch: 0)
        lastSpeedSendAt = Date()
        lastSentSpeed = (0, 0)
        do { try device?.gimbalAngles(pan: t.pan, tilt: t.tilt) } catch { fail("aim", error) }
        Log.write(String(format: "aim arrived after %.2f s at pan %.0f tilt %.0f (target %.0f, %.0f)",
                         Date().timeIntervalSince(aimStartedAt), state.pan, state.tilt, t.pan, t.tilt))
        if aimReleased { state.aimTarget = nil }   // still dragging: keep showing the target
        publish()
    }

    /// Fallback in the poll: never leave a stale target on screen.
    private func updateAim(_ now: Date) {
        guard state.aimTarget != nil, !aimActive, !aimPending, aimReleased, !state.waking else { return }
        state.aimTarget = nil
        if state.nudge == .held && !state.moving { state.nudge = .paused(resumeAt: now.addingTimeInterval(tuning.nudgeResumeDelay)) }
    }

    /// Run `action` now if the camera is awake, otherwise wake it and run it once awake.
    private func whenAwake(_ action: @escaping () -> Void) {
        guard device != nil else { flash("No camera connected"); publish(); return }
        if lastPoll == .distantPast { lastPoll = Date(); poll() }   // fresh attach: learn the real state first
        if state.userAsleep {   // the user put it to sleep: only an explicit wake undoes that
            flash("Camera is asleep — press s or ↩ to wake")
            publish()
            return
        }
        if state.awake && !state.waking { action(); return }
        awaitingAwake.append(action)
        if wakeRequestedAt == nil {
            do {
                try device?.wake()
                wakeRequestedAt = Date()
                state.waking = true
                Log.write("wake sent")
                flash("Waking — unfolding gimbal…")
                publish()
            } catch { fail("wake", error); awaitingAwake.removeAll() }
        }
    }

    private func scheduleRestore(_ reason: String, delay: TimeInterval = 0) {
        positionRestoreIssued = false
        restorePending = true
        restoreReason = reason
        restoreNotBefore = Date().addingTimeInterval(delay)
        restoreDeadline = nil
        Log.write("restore scheduled (\(reason)); wants tracking=\(prefs.tracking) zoom=\(prefs.zoom)")
        rearmPoll()
    }

    /// The poll interval the current state needs; nil = no polling at all. A pending restore
    /// only polls fast once it can run (camera awake); while asleep the slow poll sees the
    /// wake, and the restore then runs.
    private var pollInterval: TimeInterval? {
        if device == nil { return pendingService != 0 ? 1 : nil }   // retry a failed open once a second
        let fast = fastPollingRequested || state.moving || state.waking || state.nudge != .none
            || (restorePending && state.awake && !state.userAsleep)
        return fast ? tuning.fastPoll : tuning.slowPoll
    }

    /// Re-arm the poll timer when the needed interval changes. Called wherever the inputs of
    /// `pollInterval` change (publish() covers most of them).
    private func rearmPoll() {
        guard let t = timer else { return }
        let interval = pollInterval
        guard interval != timerInterval else { return }
        timerInterval = interval
        guard let interval else { t.schedule(deadline: .distantFuture, repeating: .never); return }
        let wait = max(0, lastPoll.addingTimeInterval(interval).timeIntervalSinceNow)
        let leeway: DispatchTimeInterval = interval >= 1 ? .milliseconds(Int(interval * 250)) : .milliseconds(10)
        t.schedule(deadline: .now() + wait, repeating: interval, leeway: leeway)
    }

    private func tick() {
        if device == nil {
            tryOpenPending()
        } else {
            lastPoll = Date()
            poll()
        }
        rearmPoll()
    }

    private func poll() {
        guard let dev = device else { return }
        let now = Date()
        let s: Obsbot.Status
        do {
            s = try dev.status()
            // Asleep with the overlay hidden: the status is all that matters until it wakes.
            if s.awake || fastPollingRequested || wakeRequestedAt != nil {
                let z = try dev.zoom()
                let pt = try dev.panTilt()
                state.zoom = z; state.pan = pt.pan; state.tilt = pt.tilt
                if let fa = try? dev.focusAuto() { state.focusAuto = fa }
                if let f = try? dev.focus(), Date().timeIntervalSince(lastFocusRequest) > 1 { state.focus = f }
            }
            consecutiveErrors = 0
        } catch {
            consecutiveErrors += 1
            if consecutiveErrors == 1 || consecutiveErrors % 20 == 0 { Log.write("poll error #\(consecutiveErrors): \(error)") }
            return
        }
        let wasAwake = state.awake
        state.awake = s.awake
        state.aiWorkMode = s.aiWorkMode
        state.trackingActive = s.humanTracking

        if s.awake && !wasAwake {
            awakeSince = now
            Log.write("camera awake (status byte2=0)")
            if !restorePending { scheduleRestore("wake", delay: tuning.wakeSettle) }
            else { restoreNotBefore = max(restoreNotBefore, now.addingTimeInterval(tuning.wakeSettle)) }
        }
        if !s.awake && wasAwake { Log.write("camera asleep (gimbal stowed)\(state.userAsleep ? " — user sleep" : "")") }
        // Something else (a call app) woke the camera after the user put it to sleep: accept that.
        if state.userAsleep && s.awake && !wasAwake && now.timeIntervalSince(sleepRequestedAt) > 3 {
            state.userAsleep = false
            Log.write("camera woken by something else; user sleep ended")
        }

        // finish a wake we asked for
        if let asked = wakeRequestedAt {
            // awake is reported at once, but the gimbal needs ~2 s to unfold from the stowed
            // pose and ignores commands meanwhile: wait until it is level (or 3 s passed).
            let unfolded = state.tilt > -10 || now.timeIntervalSince(asked) > 3
            if s.awake && unfolded && now.timeIntervalSince(asked) >= 0.3 {
                wakeRequestedAt = nil
                state.waking = false
                let actions = awaitingAwake; awaitingAwake.removeAll()
                Log.write("wake confirmed after \(String(format: "%.1f", now.timeIntervalSince(asked))) s; running \(actions.count) queued action(s)")
                actions.forEach { $0() }
            } else if now.timeIntervalSince(asked) > 5 {
                wakeRequestedAt = nil
                state.waking = false
                awaitingAwake.removeAll()
                flash("Camera did not wake up")
                Log.write("wake timed out")
            }
        }

        updateAim(now)
        captureState(force: false)
        runRestore(now)
        runNudge(now)
        runTrackingReconciler(now)
        publish()
    }

    private func runRestore(_ now: Date) {
        guard restorePending, state.awake, !state.waking, !state.userAsleep, now >= restoreNotBefore, let dev = device else { return }
        if !prefs.hasRemembered {
            // First run: nothing remembered yet, so learn the camera's state instead of overriding it.
            prefs.tracking = state.trackingActive
            prefs.zoom = state.zoom
            prefs.focusAuto = state.focusAuto
            prefs.focus = state.focus
            prefs.hasRemembered = true
            restoredOnceSinceAttach = true
            state.desiredTracking = prefs.tracking
            state.desiredZoom = prefs.zoom
            Log.write("first run: adopted camera state as remembered (tracking=\(prefs.tracking) zoom=\(prefs.zoom))")
            restorePending = false
            return
        }
        if restoreDeadline == nil {
            restoreDeadline = now.addingTimeInterval(tuning.restoreWindow)
            trackingWantedSince = now
            Log.write("restore (\(restoreReason)) running: camera zoom=\(state.zoom) ai=\(state.aiWorkMode); want zoom=\(prefs.zoom) tracking=\(prefs.tracking)")
        }
        let wantZoom = prefs.zoom
        if state.zoom != wantZoom {
            if now.timeIntervalSince(lastZoomWrite) > 1.5 {
                do { try dev.setZoom(wantZoom); lastZoomWrite = now; Log.write("restore: zoom \(state.zoom) -> \(wantZoom)") }
                catch { fail("restore zoom", error) }
            }
        }
        // focus: mode first, then the manual value
        var focusOK = state.focusAuto == prefs.focusAuto && (prefs.focusAuto || state.focus == prefs.focus)
        if !focusOK && now.timeIntervalSince(lastFocusRequest) > 1.5 {
            do {
                if state.focusAuto != prefs.focusAuto { try dev.setFocusAuto(prefs.focusAuto) }
                if !prefs.focusAuto { try dev.setFocus(prefs.focus) }
                state.focusAuto = prefs.focusAuto
                if !prefs.focusAuto { state.focus = prefs.focus }
                lastFocusRequest = now
                Log.write("restore: focus -> \(prefs.focusAuto ? "auto" : "manual \(prefs.focus)")")
                focusOK = true
            } catch { fail("restore focus", error) }
        }
        // tracking is handled by the reconciler, which runs every poll
        let trackingOK = prefs.tracking == state.trackingActive
        // Position: only when tracking is remembered OFF (with tracking on the camera points
        // itself at the face), and only once tracking is really off, so it cannot steer away.
        // Uses the same gentle planned move as clicking in the picture.
        var positionOK = true
        if !prefs.tracking, let p = prefs.position {
            let off = abs(state.pan - p.pan) > 2 || abs(state.tilt - p.tilt) > 2
            if off && !positionRestoreIssued && !state.trackingActive && motionTimer == nil {
                positionRestoreIssued = true
                Log.write(String(format: "restore: position %.0f,%.0f -> %.0f,%.0f (gentle move)", state.pan, state.tilt, p.pan, p.tilt))
                aim(pan: p.pan, tilt: p.tilt, final: true)
            }
            positionOK = !off || (positionRestoreIssued && !aimActive && state.aimTarget == nil && motionTimer == nil)
        }
        if state.zoom == wantZoom && trackingOK && focusOK && positionOK {
            Log.write("restore (\(restoreReason)) done: zoom=\(state.zoom) tracking=\(state.trackingActive) focus=\(state.focusAuto ? "auto" : "\(state.focus)") position=\(String(format: "%.0f,%.0f", state.pan, state.tilt))")
            restorePending = false
            restoredOnceSinceAttach = true
        } else if let d = restoreDeadline, now > d {
            Log.write("restore (\(restoreReason)) window ended: zoom=\(state.zoom)/\(wantZoom) tracking=\(state.trackingActive)/\(prefs.tracking) focusOK=\(focusOK) positionOK=\(positionOK)" +
                      (prefs.tracking && !state.trackingActive ? " (no face in view? tracking keeps retrying)" : ""))
            restorePending = false
            restoredOnceSinceAttach = true
        }
    }

    /// Keep the remembered position current while the camera is awake and settled, so an
    /// auto-sleep or unplug (seen only afterwards) still has a recent value. Skips the stowed
    /// pose, the first seconds after waking (unfolding), moves in progress, and anything before
    /// the first restore after attach/launch (the camera would still show its reset state).
    private func captureState(force: Bool) {
        guard device != nil, state.awake, !state.waking, !state.userAsleep || force else { return }
        guard state.tilt > -75 else { return }                                 // stowed / stowing
        guard Date().timeIntervalSince(awakeSince) > tuning.wakeSettle + 1 else { return }
        guard !force ? (!restorePending && restoredOnceSinceAttach && motionTimer == nil && !aimActive && state.aimTarget == nil) : true else { return }
        let p = AimTarget(pan: state.pan.rounded(), tilt: state.tilt.rounded())
        // continuous capture needs two equal readings in a row, so a pose caught mid-move
        // (e.g. while the gimbal stows for auto-sleep) is never saved
        if !force {
            defer { lastCaptureCandidate = p }
            guard let prev = lastCaptureCandidate, abs(prev.pan - p.pan) <= 1, abs(prev.tilt - p.tilt) <= 1 else { return }
        }
        if prefs.position != p { prefs.position = p }
    }

    private func runNudge(_ now: Date) {
        switch state.nudge {
        case .paused(let at) where now >= at:
            guard state.desiredTracking else { state.nudge = .none; return }
            do { try device?.setTracking(true); lastTrackingWrite = now; Log.write("nudge: resuming tracking") }
            catch { fail("resume tracking", error) }
            state.nudge = .reacquiring(since: now)
        case .reacquiring(let since):
            if state.trackingActive {
                Log.write(String(format: "nudge: tracking active again %.1f s after resume", now.timeIntervalSince(since)))
                state.nudge = .none
            } else if now.timeIntervalSince(since) > tuning.reacquireTimeout {
                Log.write("nudge: camera did not lock on within \(tuning.reacquireTimeout) s; reconciler keeps retrying")
                state.nudge = .none
            }
        default: break
        }
    }

    /// Keep the camera's tracking in line with the remembered preference. Turning tracking
    /// on only sticks while a person is in view, so this retries every few seconds.
    private func runTrackingReconciler(_ now: Date) {
        guard let dev = device, state.awake, !state.waking, !state.userAsleep, !state.moving, state.nudge == .none, state.aimTarget == nil,
              now >= restoreNotBefore else { return }
        let mode = state.aiWorkMode
        if mode == 6 { return } // transient while the camera switches framing
        let want = state.desiredTracking
        let active = mode == Obsbot.AIWorkMode.human.rawValue
        state.noFaceHint = want && !active && now.timeIntervalSince(trackingWantedSince) > tuning.reacquireTimeout
        guard want != active, now.timeIntervalSince(lastTrackingWrite) >= tuning.trackingRetryInterval else { return }
        if !want && mode != 0 && !active { return } // another AI mode (group/hand/...) the user picked elsewhere
        do {
            try dev.setTracking(want)
            lastTrackingWrite = now
            Log.write("reconcile: tracking -> \(want) (camera ai mode was \(mode))")
        } catch { fail("reconcile tracking", error) }
    }

    private func flash(_ text: String) {
        state.message = text
        state.messageID &+= 1
    }

    private func fail(_ what: String, _ error: Error) {
        Log.write("\(what) failed: \(error)")
        flash("USB error: \(what)")
    }

    private func publish() {
        rearmPoll()
        guard state != lastPublished else { return }
        lastPublished = state
        let s = state
        DispatchQueue.main.async { self.onChange?(s) }
    }

    // MARK: attach / detach (IOKit notifications on `queue`)

    private func startMonitoring() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { Log.write("IONotificationPortCreate failed"); return }
        notifyPort = port
        IONotificationPortSetDispatchQueue(port, queue)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let added: IOServiceMatchingCallback = { refcon, iter in
            Unmanaged<CameraController>.fromOpaque(refcon!).takeUnretainedValue().handleAdded(iter)
        }
        let removed: IOServiceMatchingCallback = { refcon, iter in
            Unmanaged<CameraController>.fromOpaque(refcon!).takeUnretainedValue().handleRemoved(iter)
        }
        var kr = IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, ObsbotDevice.matchingDictionary(), added, ctx, &addedIter)
        if kr != KERN_SUCCESS { Log.write("add-notification failed \(kr)") }
        kr = IOServiceAddMatchingNotification(port, kIOTerminatedNotification, ObsbotDevice.matchingDictionary(), removed, ctx, &removedIter)
        if kr != KERN_SUCCESS { Log.write("terminate-notification failed \(kr)") }
        handleAdded(addedIter, initial: true)   // also arms the notification
        handleRemoved(removedIter)
    }

    private func handleAdded(_ iter: io_iterator_t, initial: Bool = false) {
        while case let svc = IOIteratorNext(iter), svc != 0 {
            if pendingService != 0 { IOObjectRelease(pendingService) }
            pendingService = svc   // keep the reference until opened
            Log.write(initial ? "camera present at launch" : "camera attached")
            pendingIsInitial = initial
            tryOpenPending()
        }
        rearmPoll()
    }

    private var pendingIsInitial = false
    private var openAttempts = 0

    private func tryOpenPending() {
        guard pendingService != 0 else { return }
        do {
            let dev = try ObsbotDevice(service: pendingService)
            IOObjectRelease(pendingService); pendingService = 0
            device = dev
            openAttempts = 0
            consecutiveErrors = 0
            state.connected = true
            state.awake = false
            restoredOnceSinceAttach = false
            awakeSince = Date()
            Log.write("device opened (registry id \(dev.registryID))")
            scheduleRestore(pendingIsInitial ? "launch" : "attach", delay: pendingIsInitial ? 0 : tuning.attachSettle)
            lastPoll = .distantPast
            publish()
        } catch {
            openAttempts += 1
            if openAttempts == 1 || openAttempts % 10 == 0 { Log.write("open failed (attempt \(openAttempts)): \(error); retrying") }
        }
    }

    private func handleRemoved(_ iter: io_iterator_t) {
        while case let svc = IOIteratorNext(iter), svc != 0 {
            var id: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(svc, &id)
            IOObjectRelease(svc)
            if device?.registryID == id || device == nil {
                Log.write("camera detached")
                motionTimer?.cancel(); motionTimer = nil
                axisPan = Axis(); axisTilt = Axis()
                joystickActive = false; aimActive = false; analogV = (0, 0); analogF = (0, 0)
                device = nil
                if pendingService != 0 { IOObjectRelease(pendingService); pendingService = 0 }
                restorePending = false
                awaitingAwake.removeAll(); wakeRequestedAt = nil
                let keepDesired = (state.desiredTracking, state.desiredZoom)
                state = CameraState()
                (state.desiredTracking, state.desiredZoom) = keepDesired
                publish()
            }
        }
        rearmPoll()
    }
}
