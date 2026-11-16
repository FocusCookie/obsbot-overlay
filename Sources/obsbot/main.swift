import Foundation
import ObsbotKit

// Command-line access to the same protocol code the app uses.
let usage = """
usage: obsbot <command>
  status                    decoded state (awake, AI mode, zoom, pan/tilt)
  wake | sleep              vendor wake/sleep frame (the gimbal unfolds / stows)
  track on|off              human tracking on/off (XU selector 6)
  zoom <0-12>               zoom, 0 = 1.0x ... 12 = 4.0x
  pt <pan> <tilt>           absolute pan/tilt in degrees
  move <pan> <tilt> <ms>    relative move, pan/tilt in -1/0/1, stop after ms
  stop                      stop any relative move
  controller <seconds> [tracking on|off] [zoom N]
                            run the app's CameraController headless (attach/restore/reconcile
                            logic) with in-memory remembered settings, printing state changes
"""

final class MemoryPrefs: CameraPreferences {
    var tracking: Bool; var zoom: Int; var hasRemembered = true
    init(tracking: Bool, zoom: Int) { self.tracking = tracking; self.zoom = zoom }
}

func describe(_ s: Obsbot.Status, _ dev: ObsbotDevice) throws -> String {
    let z = try dev.zoom(), pt = try dev.panTilt()
    return String(format: "awake=%@ ai=%d/%d tracking=%@ zoom=%d (%.2fx) pan=%.0f tilt=%.0f",
                  s.awake ? "yes" : "no", s.aiWorkMode, s.aiFraming, s.humanTracking ? "on" : "off",
                  z, Obsbot.zoomRatio(z), pt.pan, pt.tilt)
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { print(usage); exit(1) }

do {
    if cmd == "controller" {
        Log.echoToStderr = true
        let secs = Double(args.count > 1 ? args[1] : "30") ?? 30
        var tracking = false, zoom = 0
        var i = 2
        while i + 1 < args.count {
            if args[i] == "tracking" { tracking = args[i + 1] == "on" }
            if args[i] == "zoom" { zoom = Int(args[i + 1]) ?? 0 }
            i += 2
        }
        let c = CameraController(preferences: MemoryPrefs(tracking: tracking, zoom: zoom))
        c.onChange = { s in
            print(String(format: "state: connected=%@ awake=%@ waking=%@ tracking=%@ (want %@) zoom=%d (want %d) pan=%.0f tilt=%.0f nudge=%@%@",
                         "\(s.connected)", "\(s.awake)", "\(s.waking)", "\(s.trackingActive)", "\(s.desiredTracking)",
                         s.zoom, s.desiredZoom, s.pan, s.tilt, "\(s.nudge)", s.noFaceHint ? " noFace" : ""))
        }
        c.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + secs) { exit(0) }
        dispatchMain()
    }

    let dev = try ObsbotDevice.findFirst()
    switch cmd {
    case "status": print(try describe(try dev.status(), dev))
    case "wake": try dev.wake()
    case "sleep": try dev.sleep()
    case "track": try dev.setTracking(args.count > 1 && args[1] == "on")
    case "zoom": try dev.setZoom(Int(args[1]) ?? 0)
    case "pt": try dev.setPanTilt(pan: Double(args[1]) ?? 0, tilt: Double(args[2]) ?? 0)
    case "move":
        try dev.moveRelative(pan: Int(args[1]) ?? 0, tilt: Int(args[2]) ?? 0, panSpeed: 30, tiltSpeed: 30)
        usleep(UInt32((Int(args[3]) ?? 500) * 1000))
        try dev.stopMove()
    case "stop": try dev.stopMove()
    case "seq":
        // seq <steps...>: v:<yaw>,<pitch> | a:<pan>,<tilt> | r (UVC relative stop) | w:<ms>
        // prints the position every 50 ms throughout and for 2 s after
        let t0 = Date()
        func pos() -> String { let p = try? dev.panTilt(); return String(format: "%.0f:%.0f/%.0f", Date().timeIntervalSince(t0) * 1000, p?.pan ?? .nan, p?.tilt ?? .nan) }
        var out: [String] = []
        func waitMs(_ ms: Double) { let end = Date().addingTimeInterval(ms / 1000); while Date() < end { out.append(pos()); usleep(50_000) } }
        for step in args.dropFirst() {
            let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
            let v = parts.count > 1 ? parts[1].split(separator: ",").compactMap { Double($0) } : []
            switch parts[0] {
            case "v": try dev.gimbalSpeed(yaw: Float(v[0]), pitch: Float(v[1])); out.append("[v \(parts[1])]")
            case "a": try dev.setPanTilt(pan: v[0], tilt: v[1]); out.append("[a \(parts[1])]")
            case "r": try dev.stopMove(); out.append("[r]")
            case "w": waitMs(v[0])
            default: break
            }
        }
        waitMs(2000)
        print(out.joined(separator: " "))
    case "measure":
        // measure uvc|vendor <speed> <holdMs>        constant speed (pan, positive direction)
        // measure ramp <maxSpeed> <holdMs> <rampMs>   uvc speed re-sent every 25 ms, smoothstep up and down
        // measure vramp <maxDegPerSec> <holdMs> <rampMs>   same with the vendor speed command
        let mode = args[1], speed = Double(args[2]) ?? 10, hold = Double(args[3]) ?? 500
        let ramp = args.count > 4 ? Double(args[4]) ?? 300 : 300
        let t0 = Date()
        var samples: [(Double, Double)] = []
        func sample() { if let p = try? dev.panTilt() { samples.append((Date().timeIntervalSince(t0) * 1000, mode == "udownt" ? p.tilt : p.pan)) } }
        func smooth(_ x: Double) -> Double { let c = max(0, min(1, x)); return c * c * (3 - 2 * c) }
        var stopped = false, started = false
        var lastSend = -1e9
        while true {
            let ms = Date().timeIntervalSince(t0) * 1000
            if mode == "vrep" || mode == "urep" {
                // re-send the same speed every `ramp` ms until hold, then stop
                if ms < hold {
                    if ms - lastSend >= ramp {
                        lastSend = ms
                        if mode == "vrep" { try dev.gimbalSpeed(yaw: Float(speed), pitch: 0) }
                        else { try dev.moveRelative(pan: 1, tilt: 0, panSpeed: Int(speed), tiltSpeed: 1) }
                    }
                } else if !stopped {
                    if mode == "vrep" { try dev.gimbalSpeed(yaw: 0, pitch: 0) } else { try dev.stopMove() }
                    stopped = true
                }
            } else if mode == "udown" || mode == "udownt" {
                // same as vdown with the UVC relative command; speed in UVC units (pan ~2.1 deg/s each)
                let v = ms < hold ? speed : max(0, speed * (1 - (ms - hold) / ramp))
                let u = Int(v.rounded())
                if ms < hold + ramp && u > 0 {
                    if mode == "udown" { try dev.moveRelative(pan: 1, tilt: 0, panSpeed: u, tiltSpeed: 1) }
                    else { try dev.moveRelative(pan: 0, tilt: 1, panSpeed: 1, tiltSpeed: u) }
                } else if !stopped { try dev.stopMove(); stopped = true }
            } else if mode == "vdown" {
                // hold `speed`, then decrease linearly to 0 over rampMs; sends at most every
                // OBSBOT_SEND_MS (default: every loop, ~30 ms)
                let gap = Double(ProcessInfo.processInfo.environment["OBSBOT_SEND_MS"] ?? "0") ?? 0
                let v = ms < hold ? speed : max(0, speed * (1 - (ms - hold) / ramp))
                if ms < hold + ramp { if ms - lastSend >= gap { lastSend = ms; try dev.gimbalSpeed(yaw: Float(v), pitch: 0) } }
                else if !stopped { try dev.gimbalSpeed(yaw: 0, pitch: 0); stopped = true }
            } else if mode == "ramp" || mode == "vramp" {
                let up = smooth(ms / ramp)
                let down = ms < hold ? 1 : smooth(1 - (ms - hold) / ramp)
                let v = speed * min(up, down)
                if ms >= hold + ramp {
                    if !stopped { if mode == "ramp" { try dev.stopMove() } else { try dev.gimbalSpeed(yaw: 0, pitch: 0) }; stopped = true }
                } else if mode == "ramp" { try dev.moveRelative(pan: 1, tilt: 0, panSpeed: max(1, Int(v.rounded())), tiltSpeed: 1) }
                else { try dev.gimbalSpeed(yaw: Float(v), pitch: 0) }
            } else if !started {
                started = true
                if mode == "uvc" { try dev.moveRelative(pan: 1, tilt: 0, panSpeed: Int(speed), tiltSpeed: 1) }
                else { try dev.gimbalSpeed(yaw: Float(speed), pitch: 0) }
            } else if !stopped && ms >= hold {
                if mode == "uvc" { try dev.stopMove() } else { try dev.gimbalSpeed(yaw: 0, pitch: 0) }
                stopped = true
            }
            sample()
            if ms > hold + ((mode == "ramp" || mode == "vramp" || mode == "vdown" || mode == "udown" || mode == "udownt") ? ramp : 0) + 900 { break }
            usleep(25_000)
        }
        let start = samples.first?.1 ?? 0
        print(samples.map { String(format: "%.0f:%.0f", $0.0, $0.1 - start) }.joined(separator: " "))
        print(String(format: "total %.0f deg", (samples.last?.1 ?? 0) - start))
    default: print(usage); exit(1)
    }
} catch {
    FileHandle.standardError.write("error: \(error)\n".data(using: .utf8)!)
    exit(2)
}
