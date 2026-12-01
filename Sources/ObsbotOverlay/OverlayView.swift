import SwiftUI
import AVFoundation
import ObsbotKit

// Native rebuild of prototype variant B ("Radar pad"), with the live preview filling the field
// and variant C's "nudge" behaviour for manual moves while tracking is on.

private let panMax = 130.0, tiltMax = 90.0
// Approximate field of view of the Tiny SE at 1.0x, used to size the aim rectangle.
private let hfov = 78.0, vfov = 49.0

struct OverlayView: View {
    @ObservedObject var model: OverlayModel
    let previewLayer: AVCaptureVideoPreviewLayer?
    var useBlur = true   // false for offscreen snapshots (ImageRenderer cannot draw AppKit views)
    @State private var grabOffset: CGSize? = nil   // drag: offset from the pointer to the rectangle centre

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 8) {
                    field
                    coords
                    FocusRow(model: model)
                }
                zoomLadder
            }
            .opacity(model.cam.connected ? 1 : 0.75)
            footer
        }
        .padding(EdgeInsets(top: 14, leading: 16, bottom: 16, trailing: 16))
        .frame(width: 680)
        .background {
            if useBlur { VisualEffect().clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous)) }
        }
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
    }

    // MARK: header

    private var dotColor: Color {
        if !model.cam.connected { return .red }
        if !model.cam.awake || model.cam.waking { return .orange }
        return .green
    }

    private var statusText: String {
        let c = model.cam
        if !c.connected { return "Not connected" }
        if c.waking { return "Waking…" }
        if c.userAsleep { return "Asleep — s or ↩ wakes it" }
        if !c.awake { return "Asleep — gimbal stowed" }
        switch c.nudge {
        case .held, .paused: return "Tracking paused — you are steering"
        case .reacquiring: return "Resuming tracking…"
        case .none: break
        }
        if c.trackingActive { return "Tracking — camera steers itself" }
        if c.desiredTracking { return "Tracking on — looking for a face" }
        return "Ready · manual control"
    }

    private var trackingSwitchOn: Bool { model.cam.desiredTracking }

    private var header: some View {
        HStack(spacing: 10) {
            Circle().fill(dotColor).frame(width: 8, height: 8)
            Text("OBSBOT Tiny SE").font(.system(size: 13, weight: .semibold))
            Text(statusText).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 8)
            Button { model.onSleepToggle?() } label: {
                HStack(spacing: 5) {
                    Keycap("s", id: "s", model: model, disabled: !model.cam.connected)
                    Image(systemName: sleeping ? "sun.max" : "moon.zzz").font(.system(size: 11))
                    Text(sleeping ? "Wake" : "Sleep").font(.system(size: 12))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!model.cam.connected)
            .opacity(model.cam.connected ? 1 : 0.4)
            Button { model.controller.toggleTracking() } label: { trackingSwitch }
                .buttonStyle(.plain)
                .disabled(!model.cam.connected)
        }
    }

    private var sleeping: Bool { model.cam.connected && (!model.cam.awake || model.cam.userAsleep) && !model.cam.waking }

    private var trackingSwitch: some View {
        Group {
            HStack(spacing: 8) {
                Keycap("f", id: "f", model: model, disabled: !model.cam.connected)
                Text("Face tracking").font(.system(size: 12)).foregroundStyle(.secondary)
                ZStack(alignment: trackingSwitchOn ? .trailing : .leading) {
                    Capsule().fill(trackingSwitchOn ? (isPaused ? Color.orange : Color.green) : Color.primary.opacity(0.13))
                    Circle().fill(.white).shadow(radius: 1, y: 1).padding(2)
                }
                .frame(width: 32, height: 18)
                .animation(.easeOut(duration: 0.15), value: trackingSwitchOn)
            }
            .contentShape(Rectangle())
            .opacity(model.cam.connected ? 1 : 0.4)
        }
    }

    private var isPaused: Bool { model.cam.nudge != .none }

    // MARK: field

    private var field: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.035))
                if let layer = previewLayer, model.preview == .running, model.cam.connected {
                    PreviewLayerView(layer: layer)
                        .overlay(Color.black.opacity(model.cam.awake ? 0.12 : 0.45))
                }
                Canvas { ctx, sz in drawField(ctx, sz) }
                fieldMessage
            }
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { g in aimDrag(g, size: size, final: false) }
                .onEnded { g in aimDrag(g, size: size, final: true) })
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5))
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
    }

    private var previewShowing: Bool { model.preview == .running && model.cam.connected }

    /// Click or drag in the field: absolute pan/tilt. Grabbing the rectangle keeps the
    /// grab offset, so it does not jump to the pointer.
    private func aimDrag(_ g: DragGesture.Value, size: CGSize, final: Bool) {
        guard model.cam.connected else { return }
        let W = size.width, H = size.height
        if grabOffset == nil {
            let c = model.cam
            let x = (model.userPan + panMax) / (2 * panMax) * W, y = (tiltMax - c.tilt) / (2 * tiltMax) * H
            let zoom = Obsbot.zoomRatio(c.zoom)
            let fw = (hfov / zoom) / (2 * panMax) * W, fh = (vfov / zoom) / (2 * tiltMax) * H
            let inside = abs(g.startLocation.x - x) <= fw / 2 && abs(g.startLocation.y - y) <= fh / 2
            grabOffset = inside && c.awake ? CGSize(width: x - g.startLocation.x, height: y - g.startLocation.y) : .zero
        }
        let off = grabOffset ?? .zero
        let px = g.location.x + off.width, py = g.location.y + off.height
        let userPan = max(-panMax, min(panMax, px / W * 2 * panMax - panMax))
        let tilt = max(-tiltMax, min(tiltMax, tiltMax - py / H * 2 * tiltMax))
        model.aim(userPan: userPan, tilt: tilt, final: final)
        if final { grabOffset = nil }
    }

    private func drawField(_ ctx: GraphicsContext, _ sz: CGSize) {
        let W = sz.width, H = sz.height
        let px = { (p: Double) in (p + panMax) / (2 * panMax) * W }
        let py = { (t: Double) in (tiltMax - t) / (2 * tiltMax) * H }
        let lineColor = previewShowing ? Color.white.opacity(0.22) : Color.primary.opacity(0.09)
        let labelColor = previewShowing ? Color.white.opacity(0.7) : Color.primary.opacity(0.38)
        for p in [-90.0, -45, 0, 45, 90] {
            var path = Path(); path.move(to: CGPoint(x: px(p), y: 0)); path.addLine(to: CGPoint(x: px(p), y: H))
            ctx.stroke(path, with: .color(lineColor), lineWidth: p == 0 ? 1.2 : 0.8)
        }
        for t in [-45.0, 0, 45] {
            var path = Path(); path.move(to: CGPoint(x: 0, y: py(t))); path.addLine(to: CGPoint(x: W, y: py(t)))
            ctx.stroke(path, with: .color(lineColor), lineWidth: t == 0 ? 1.2 : 0.8)
        }
        let font = Font.system(size: 9)
        ctx.draw(Text("−130°").font(font).foregroundStyle(labelColor), at: CGPoint(x: 8, y: H - 8), anchor: .bottomLeading)
        ctx.draw(Text("+130°").font(font).foregroundStyle(labelColor), at: CGPoint(x: W - 8, y: H - 8), anchor: .bottomTrailing)
        ctx.draw(Text("+90°").font(font).foregroundStyle(labelColor), at: CGPoint(x: px(0) - 4, y: 6), anchor: .topTrailing)
        ctx.draw(Text("−90°").font(font).foregroundStyle(labelColor), at: CGPoint(x: px(0) - 4, y: H - 8), anchor: .bottomTrailing)

        let c = model.cam
        guard c.connected else { return }
        if !c.awake || c.waking {
            let s = CGPoint(x: px(0), y: py(-90) - 26)
            ctx.stroke(Path(ellipseIn: CGRect(x: s.x - 7, y: s.y - 7, width: 14, height: 14)),
                       with: .color(labelColor), style: StrokeStyle(lineWidth: 1.5, dash: [2, 3]))
            ctx.draw(Text("stowed").font(.system(size: 10)).foregroundStyle(labelColor), at: CGPoint(x: s.x + 12, y: s.y), anchor: .leading)
            return
        }
        // edge flash when the gimbal sits at a limit
        let orange = Color.orange
        if model.userPan <= -panMax + 1 { ctx.fill(Path(CGRect(x: 0, y: 0, width: 4, height: H)), with: .color(orange)) }
        if model.userPan >= panMax - 1 { ctx.fill(Path(CGRect(x: W - 4, y: 0, width: 4, height: H)), with: .color(orange)) }
        if c.tilt >= tiltMax - 1 { ctx.fill(Path(CGRect(x: 0, y: 0, width: W, height: 4)), with: .color(orange)) }
        if c.tilt <= -tiltMax + 1 { ctx.fill(Path(CGRect(x: 0, y: H - 4, width: W, height: 4)), with: .color(orange)) }

        let zoom = Obsbot.zoomRatio(c.zoom)
        let x = px(max(-panMax, min(panMax, model.userPan))), y = py(max(-tiltMax, min(tiltMax, c.tilt)))
        let fw = (hfov / zoom) / (2 * panMax) * W, fh = (vfov / zoom) / (2 * tiltMax) * H
        // commanded position while dragging (dashed); the solid rectangle is where the gimbal really is
        if let t = model.userAimTarget {
            let tr = CGRect(x: px(t.pan) - fw / 2, y: py(t.tilt) - fh / 2, width: fw, height: fh)
            ctx.stroke(Path(roundedRect: tr, cornerRadius: 3), with: .color(previewShowing ? .white : .primary),
                       style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
        }
        let rect = CGRect(x: x - fw / 2, y: y - fh / 2, width: fw, height: fh)
        let tint: Color = c.trackingActive && c.nudge == .none ? .green : (c.nudge != .none ? .orange : .accentColor)
        ctx.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(tint.opacity(previewShowing ? 0.10 : 0.16)))
        ctx.stroke(Path(roundedRect: rect, cornerRadius: 3), with: .color(tint), lineWidth: previewShowing ? 1.8 : 1.2)
        var cross = Path()
        cross.move(to: CGPoint(x: x - 6, y: y)); cross.addLine(to: CGPoint(x: x + 6, y: y))
        cross.move(to: CGPoint(x: x, y: y - 6)); cross.addLine(to: CGPoint(x: x, y: y + 6))
        ctx.stroke(cross, with: .color(tint), lineWidth: 1.5)
    }

    @ViewBuilder private var fieldMessage: some View {
        let c = model.cam
        if !c.connected {
            centred("No camera", "Connect the OBSBOT Tiny SE over USB")
        } else if c.waking {
            centred("Waking…", "unfolding gimbal")
        } else if !c.awake {
            centred("Asleep", "press s or ↩ to wake the camera")
        } else if !previewShowing {
            VStack {
                Spacer()
                Text(previewNote).font(.system(size: 10)).foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center).padding(.horizontal, 60).padding(.bottom, 26)
            }
        }
    }

    private var previewNote: String {
        switch model.preview {
        case .disabled: return "preview disabled"
        case .off, .starting: return "starting preview…"
        case .denied: return "No camera permission for the preview — System Settings › Privacy & Security › Camera"
        case .unavailable(let why): return why
        case .running: return ""
        }
    }

    private func centred(_ title: String, _ sub: String) -> some View {
        VStack(spacing: 6) {
            Text(title).font(.system(size: 15, weight: .semibold))
            Text(sub).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .foregroundStyle(previewShowing ? Color.white : Color.secondary)
        .padding(10)
    }

    // MARK: coordinates + zoom

    private func deg(_ v: Double) -> String {
        let r = Int(v.rounded())
        return (r > 0 ? "+" : r < 0 ? "−" : "") + "\(abs(r))°"
    }

    private var coords: some View {
        HStack {
            Text("pan \(model.ready ? deg(model.userPan) : "—")")
            Spacer()
            HStack(spacing: 4) { Keycap("c", id: "c", model: model, disabled: !model.ready); Text("centre") }
            Spacer()
            Text("tilt \(model.ready ? deg(model.cam.tilt) : "—")")
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(.secondary)
    }

    private var zoomLadder: some View {
        let cur = model.cam.zoom
        return VStack(spacing: 4) {
            Text("4×")
            VStack(spacing: 0) {
                ForEach((0...12).reversed(), id: \.self) { i in
                    let isCur = i == cur
                    Capsule()
                        .fill(isCur ? Color.accentColor : (i < cur ? Color.primary : Color.primary.opacity(0.13)))
                        .frame(width: isCur ? 34 : (i % 4 == 0 ? 22 : 14), height: isCur ? 3 : 2)
                    if i > 0 { Spacer(minLength: 0) }
                }
            }
            .padding(.vertical, 4)
            .frame(maxHeight: .infinity)
            Text("1×")
            Text(String(format: "%.2f×", Obsbot.zoomRatio(cur)).replacingOccurrences(of: "0×", with: "×"))
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary)
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(.secondary)
        .frame(width: 46)
        .opacity(model.ready ? 1 : 0.35)
    }

    // MARK: footer

    private var footer: some View {
        let mvOff = !model.ready
        return HStack(alignment: .center, spacing: 16) {
            VStack(spacing: 5) {
                Grid(horizontalSpacing: 3, verticalSpacing: 3) {
                    GridRow { Color.clear.frame(width: 26, height: 26); Keycap("↑", ids: ["up", "k"], model: model, disabled: mvOff, size: 26); Color.clear.frame(width: 26, height: 26) }
                    GridRow {
                        Keycap("←", ids: ["left", "h"], model: model, disabled: mvOff, size: 26)
                        Keycap("↓", ids: ["down", "j"], model: model, disabled: mvOff, size: 26)
                        Keycap("→", ids: ["right", "l"], model: model, disabled: mvOff, size: 26)
                    }
                }
                HStack(spacing: 4) {
                    Text("or")
                    Keycap("h", id: "h", model: model, disabled: mvOff)
                    Keycap("j", id: "j", model: model, disabled: mvOff)
                    Keycap("k", id: "k", model: model, disabled: mvOff)
                    Keycap("l", id: "l", model: model, disabled: mvOff)
                }
                .opacity(mvOff ? 0.4 : 1)
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    Keycap("+", id: "+", model: model, disabled: mvOff)
                    Keycap("−", id: "-", model: model, disabled: mvOff)
                    Text("or")
                    Keycap("i", id: "i", model: model, disabled: mvOff)
                    Keycap("o", id: "o", model: model, disabled: mvOff)
                    Text("zoom")
                }
                HStack(spacing: 4) {
                    Keycap("s", id: "s", model: model, disabled: !model.cam.connected)
                    if sleeping { Text("or"); Keycap("↩", id: "return", model: model) }
                    Text(sleeping ? "wake" : "sleep")
                }
                HStack(spacing: 4) {
                    Keycap("esc", id: "esc", model: model); Text("or")
                    Keycap(model.hotkeyLabel, id: "hotkey", model: model); Text("close")
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize()
            Spacer(minLength: 0)
            JoystickView(model: model, disabled: !model.cam.connected || model.cam.userAsleep)
            Spacer(minLength: 0)
            // The periodic timeline only runs for the countdown on a visible panel: the hosting
            // view lives on while the panel is hidden, and a timeline would keep rendering.
            if case .paused = model.cam.nudge, model.interactive {
                TimelineView(.periodic(from: .now, by: 0.1)) { ctx in messageText(at: ctx.date) }
            } else {
                messageText(at: Date())
            }
        }
    }

    private func messageText(at now: Date) -> some View {
        let (text, color) = message(at: now)
        return Text(text)
            .font(.system(size: 11.5, weight: color == .secondary ? .regular : .medium))
            .foregroundStyle(color)
            .multilineTextAlignment(.trailing)
            .lineLimit(4)
            .frame(width: 150, alignment: .trailing)
    }

    private func message(at now: Date) -> (String, Color) {
        if let f = model.flash { return (f.text, f.warn ? .orange : .accentColor) }
        let c = model.cam
        guard c.connected, c.awake else { return ("", .secondary) }
        switch c.nudge {
        case .held: return ("You are steering. Tracking resumes 2 s after you let go.", .orange)
        case .paused(let at): return (String(format: "Tracking resumes in %.1f s", max(0, at.timeIntervalSince(now))), .orange)
        case .reacquiring: return ("Resuming tracking…", .orange)
        case .none: break
        }
        if c.noFaceHint { return ("No face in view — tracking resumes when you are in frame", .orange) }
        if c.trackingActive { return ("Tracking steers. Keys and stick nudge it; f turns it off.", .secondary) }
        return ("Hold a key or drag the stick to move (⇧ / stick edge = faster). Click the picture to aim.", .secondary)
    }
}

// MARK: pieces

/// Focus control. Built to the Practical UI guidelines (DESIGN.md) within the panel's
/// existing palette: a labelled toggle for the mode, two labelled buttons for manual steps
/// (never disabled: pressing one while in auto switches to manual), the mode in words as
/// well as colour, targets 24 pt high with 8 pt gaps, sentence case.
struct FocusRow: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        let c = model.cam
        let usable = c.connected && !c.userAsleep
        HStack(spacing: 12) {
            Text("Focus").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary).fixedSize()
            Button { model.controller.toggleFocusAuto() } label: {
                HStack(spacing: 8) {
                    Keycap("a", id: "a", model: model, disabled: !usable)
                    Text("Autofocus").font(.system(size: 12)).foregroundStyle(.primary)
                    ZStack(alignment: c.focusAuto ? .trailing : .leading) {
                        Capsule().fill(c.focusAuto ? Color.accentColor : Color.primary.opacity(0.13))
                        Circle().fill(.white).shadow(radius: 1, y: 1).padding(2)
                    }
                    .frame(width: 32, height: 18)
                    .animation(.easeOut(duration: 0.15), value: c.focusAuto)
                }
                .frame(minHeight: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Autofocus")
            .accessibilityValue(c.focusAuto ? "On" : "Off")

            HStack(spacing: 8) {
                FocusStepButton(title: "Nearer", key: "n", model: model, disabled: !usable) { model.controller.focusStep(1) }
                FocusStepButton(title: "Farther", key: "m", model: model, disabled: !usable) { model.controller.focusStep(-1) }
            }

            HStack(spacing: 8) {
                Text(c.focusAuto ? "Auto" : "Manual \(c.focus)")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 64, alignment: .leading)
                // position of the manual value: far (0) on the left, near (100) on the right
                HStack(spacing: 4) {
                    Text("far").font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.10)).frame(height: 4)
                            if !c.focusAuto {
                                Circle().fill(Color.primary.opacity(0.75))
                                    .frame(width: 10, height: 10)
                                    .offset(x: CGFloat(c.focus) / 100 * (g.size.width - 10))
                            }
                        }
                        .frame(maxHeight: .infinity)
                    }
                    .frame(width: 64, height: 12)
                    Text("near").font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
                }
                .opacity(c.focusAuto ? 0.5 : 1)
                .accessibilityHidden(true)
            }
            Spacer(minLength: 0)
        }
        .opacity(usable ? 1 : 0.4)
    }
}

/// Small secondary button with a key hint: border, label, hover and press states.
struct FocusStepButton: View {
    let title: String
    let key: String
    @ObservedObject var model: OverlayModel
    var disabled = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Keycap(key, id: key, model: model, disabled: disabled)
                Text(title).font(.system(size: 12)).foregroundStyle(.primary)
            }
            .padding(.leading, 4).padding(.trailing, 8)
            .frame(minHeight: 28)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(hover ? 0.08 : 0.04)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.35), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressDim())
        .onHover { hover = $0 }
        .accessibilityLabel("Focus \(title.lowercased())")
    }

    struct PressDim: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.overlay(
                RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(configuration.isPressed ? 0.12 : 0)))
        }
    }
}

/// Joystick: press anywhere in the circle, drag; deflection direction = pan/tilt direction,
/// deflection amount = speed (slow in the middle, fast at the rim). Springs back on release.
struct JoystickView: View {
    @ObservedObject var model: OverlayModel
    var disabled = false
    var diameter: CGFloat = 112
    @State private var knob: CGSize = .zero
    @State private var pressed = false
    @State private var hover = false

    private var radius: CGFloat { diameter / 2 }
    private let knobSize: CGFloat = 26

    var body: some View {
        let travel = radius - knobSize / 2 - 3
        ZStack {
            Circle().fill(Color.primary.opacity(pressed ? 0.09 : (hover ? 0.07 : 0.05)))
            Circle().strokeBorder(Color.primary.opacity(pressed ? 0.28 : 0.16), lineWidth: 0.75)
            // half-deflection ring: inside is the slow zone
            Circle().strokeBorder(Color.primary.opacity(0.10), style: StrokeStyle(lineWidth: 0.75, dash: [2, 3]))
                .frame(width: diameter * 0.5, height: diameter * 0.5)
            // direction ticks
            ForEach(0..<4, id: \.self) { i in
                Capsule().fill(Color.primary.opacity(0.22)).frame(width: 2, height: 6)
                    .offset(y: -radius + 7).rotationEffect(.degrees(Double(i) * 90))
            }
            // knob
            Circle()
                .fill(pressed ? Color.accentColor : Color.primary.opacity(hover ? 0.75 : 0.6))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.25), radius: pressed ? 3 : 1.5, y: 1)
                .frame(width: knobSize, height: knobSize)
                .offset(knob)
        }
        .frame(width: diameter, height: diameter)
        .contentShape(Circle())
        .opacity(disabled ? 0.35 : 1)
        .onHover { hover = $0 }
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { g in
                guard !disabled else { return }
                // knob jumps under the pointer, clamped to the circle
                var dx = g.location.x - radius, dy = g.location.y - radius
                let m = hypot(dx, dy)
                if m > travel { dx *= travel / m; dy *= travel / m }
                pressed = true
                knob = CGSize(width: dx, height: dy)
                model.joystick(x: dx / travel, y: -dy / travel)   // screen y grows downward
            }
            .onEnded { _ in
                pressed = false
                withAnimation(.spring(response: 0.25, dampingFraction: 0.6)) { knob = .zero }
                model.joystickRelease()
            })
        .onChange(of: model.joystickResetID) { _, _ in
            // panel closed or focus lost mid-drag: snap back
            pressed = false
            knob = .zero
        }
        .help("Drag to move the camera. Slow near the middle, fast at the edge.")
    }
}

struct Keycap: View {
    let label: String
    let ids: [String]
    @ObservedObject var model: OverlayModel
    var disabled = false
    var size: CGFloat = 20

    init(_ label: String, id: String, model: OverlayModel, disabled: Bool = false, size: CGFloat = 20) {
        self.init(label, ids: [id], model: model, disabled: disabled, size: size)
    }
    init(_ label: String, ids: [String], model: OverlayModel, disabled: Bool = false, size: CGFloat = 20) {
        self.label = label; self.ids = ids; self.model = model; self.disabled = disabled; self.size = size
    }

    var body: some View {
        let on = ids.contains { model.heldKeys.contains($0) || model.pulses.contains($0) }
        Text(label)
            .font(.system(size: size > 20 ? 13 : 11, weight: .medium))
            .foregroundStyle(on ? Color.white : Color.primary)
            .padding(.horizontal, 5)
            .frame(minWidth: size, minHeight: size, maxHeight: size)
            .background(RoundedRectangle(cornerRadius: 5).fill(on ? Color.accentColor : Color.primary.opacity(0.07)))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(on ? Color.clear : Color.primary.opacity(0.16), lineWidth: 0.5))
            .opacity(disabled && !on ? 0.32 : 1)
    }
}

struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

struct PreviewLayerView: NSViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer
    func makeNSView(context: Context) -> NSView {
        let v = LayerHost()
        v.layer = CALayer()          // layer-hosting view: set the layer first, then wantsLayer
        v.wantsLayer = true
        v.layer?.addSublayer(layer)
        v.hosted = layer
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {}

    final class LayerHost: NSView {
        var hosted: CALayer?
        override func layout() {
            super.layout()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            hosted?.frame = bounds
            CATransaction.commit()
        }
    }
}
