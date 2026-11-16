import SwiftUI
import ObsbotKit

/// `--snapshot <dir>`: renders the overlay in its main states to PNGs (no camera, no window),
/// to check the layout without a person at the screen. The blur and the live preview are
/// AppKit views, which ImageRenderer cannot draw; a flat panel colour stands in for them.
enum Snapshots {
    @MainActor static func render(to dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var base = CameraState()
        base.connected = true; base.awake = true; base.zoom = 4; base.desiredZoom = 4; base.pan = 38; base.tilt = 14
        var tracking = base; tracking.desiredTracking = true; tracking.trackingActive = true; tracking.aiWorkMode = 2
        var paused = tracking; paused.trackingActive = false; paused.nudge = .paused(resumeAt: Date().addingTimeInterval(1.4))
        var asleep = CameraState(); asleep.connected = true; asleep.awake = false; asleep.tilt = -84; asleep.userAsleep = true
        var aiming = base; aiming.aimTarget = AimTarget(pan: -20, tilt: -5); aiming.focusAuto = false; aiming.focus = 30
        let disconnected = CameraState()
        let cases: [(String, CameraState, ColorScheme)] = [
            ("default-dark", base, .dark), ("default-light", base, .light),
            ("tracking-dark", tracking, .dark), ("paused-light", paused, .light),
            ("asleep-light", asleep, .light), ("disconnected-dark", disconnected, .dark),
            ("aiming-dark", aiming, .dark),
        ]
        for (name, st, scheme) in cases {
            let model = OverlayModel(controller: CameraController(preferences: Dummy()), preview: nil)
            model.update(st)
            let view = OverlayView(model: model, previewLayer: nil, useBlur: false)
                .background(RoundedRectangle(cornerRadius: 22).fill(scheme == .dark ? Color(white: 0.17) : Color(white: 0.95)))
                .environment(\.colorScheme, scheme)
                .padding(20)
            let r = ImageRenderer(content: view)
            r.scale = 2
            if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: dir.appendingPathComponent("\(name).png"))
                print("wrote \(name).png")
            }
        }
    }

    final class Dummy: CameraPreferences { var tracking = false; var zoom = 0; var hasRemembered = true }
}
