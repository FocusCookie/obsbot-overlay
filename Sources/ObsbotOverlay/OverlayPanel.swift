import AppKit
import Combine
import SwiftUI
import ObsbotKit

/// Borderless, Spotlight-like floating panel that takes key focus without activating the app.
final class OverlayPanel: NSPanel {
    var onKeyDown: ((NSEvent) -> Bool)?
    var onKeyUp: ((NSEvent) -> Bool)?
    var onFlags: ((NSEvent) -> Void)?
    var onScroll: ((NSEvent) -> Void)?
    var onMagnify: ((NSEvent) -> Void)?

    init(content: NSView) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 680, height: 600),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .modalPanel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        becomesKeyOnlyIfNeeded = false
        contentView = content
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    // Intercept keys before the SwiftUI hosting view sees them.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown: if onKeyDown?(event) == true { return }
        case .keyUp: if onKeyUp?(event) == true { return }
        case .flagsChanged: onFlags?(event)
        case .scrollWheel: onScroll?(event); return       // anywhere over the panel: zoom
        case .magnify: onMagnify?(event); return
        default: break
        }
        super.sendEvent(event)
    }
}

/// Shows/hides the panel, routes keys into the model, runs the preview while visible.
final class OverlayController: NSObject, NSWindowDelegate {
    let model: OverlayModel
    private let panel: OverlayPanel
    private let preview: CameraPreview?
    private var previewActive = false
    private var keepOpenUntil = Date.distantPast   // focus bounces back after the permission prompt
    private var subs = Set<AnyCancellable>()

    var isVisible: Bool { panel.isVisible }

    init(model: OverlayModel, preview: CameraPreview?) {
        self.model = model
        self.preview = preview
        let host = NSHostingView(rootView: OverlayView(model: model, previewLayer: preview?.layer))
        host.sizingOptions = [.intrinsicContentSize]
        panel = OverlayPanel(content: host)
        super.init()
        panel.delegate = self
        model.onClose = { [weak self] in self?.hide() }
        model.onSleepToggle = { [weak self] in self?.toggleSleep() }
        panel.onKeyDown = { [weak self] e in
            guard let self, let k = KeyInput.from(e) else { return false }
            self.model.keyDown(k); return true
        }
        panel.onKeyUp = { [weak self] e in
            guard let self, let k = KeyInput.from(e) else { return false }
            self.model.keyUp(k); return true
        }
        panel.onFlags = { [weak self] e in self?.model.shiftChanged(e.modifierFlags.contains(.shift)) }
        panel.onScroll = { [weak self] e in self?.model.scroll(e) }
        panel.onMagnify = { [weak self] e in self?.model.magnify(e) }
        // The preview follows the camera: never open the stream while the user has put the
        // camera to sleep (an open stream must not undo that sleep).
        model.$cam.receive(on: DispatchQueue.main).sink { [weak self] _ in
            DispatchQueue.main.async { self?.updatePreview() }
        }.store(in: &subs)
        preview?.onPermissionAnswered = { [weak self] in
            guard let self, self.panel.isVisible else { return }
            // When the prompt closes, macOS hands focus to the previous app; take it back.
            self.keepOpenUntil = Date().addingTimeInterval(1.5)
            for delay in [0.0, 0.3, 0.8] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    guard self.panel.isVisible, !self.panel.isKeyWindow else { return }
                    NSApp.activate(ignoringOtherApps: true)
                    self.panel.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

    /// Sleep/wake from the panel, the `s` key or the menu. The camera refuses to sleep while
    /// any stream is open (verified), so our own preview is stopped first.
    func toggleSleep() {
        let c = model.cam
        guard c.connected else { model.show("No camera connected", warn: true); return }
        if c.userAsleep || !c.awake {
            sleepPending = false
            model.controller.wake()
            return
        }
        sleepPending = true
        model.releaseAll()
        if let preview, previewActive {
            previewActive = false
            preview.stop { [weak self] in self?.model.controller.sleep() }
        } else {
            model.controller.sleep()
        }
    }

    private var sleepPending = false

    private func updatePreview() {
        guard let preview else { return }
        if model.cam.userAsleep { sleepPending = false }
        let want = panel.isVisible && model.cam.connected && !model.cam.userAsleep && !sleepPending
        if want && !previewActive { previewActive = true; preview.start() }
        else if !want && previewActive { previewActive = false; preview.stop() }
    }

    func toggle() { panel.isVisible ? hide() : show() }

    func show() {
        guard !panel.isVisible else { panel.makeKeyAndOrderFront(nil); return }
        panel.setContentSize(panel.contentView!.fittingSize)
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        if let vf = screen?.visibleFrame {
            let size = panel.frame.size
            // centred, slightly above the middle like Spotlight
            panel.setFrameOrigin(NSPoint(x: vf.midX - size.width / 2, y: vf.midY - size.height / 2 + vf.height * 0.04))
        }
        NSApp.activate(ignoringOtherApps: true)   // an accessory app must be active to get keys
        model.interactive = true
        panel.makeKeyAndOrderFront(nil)
        model.controller.setFastPolling(true)
        updatePreview()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [panel] in
            Log.write("overlay shown (key window: \(panel.isKeyWindow), app active: \(NSApp.isActive), visible: \(panel.isVisible))")
        }
    }

    func hide() {
        guard panel.isVisible else { return }
        model.interactive = false
        model.releaseAll()
        model.controller.saveState("overlay closed")
        panel.orderOut(nil)
        NSApp.hide(nil)   // hand focus back to the app that had it
        model.controller.setFastPolling(false)
        updatePreview()
        Log.write("overlay hidden")
    }

    // Spotlight-like: losing focus closes the panel (and always stops a held move).
    // Exception: the camera permission prompt takes focus; keep the panel open behind it.
    func windowDidResignKey(_ notification: Notification) {
        model.releaseAll()   // also ends a joystick drag whose mouse-up will never arrive
        if preview?.isRequestingAccess == true { Log.write("focus went to the camera permission prompt; panel stays"); return }
        if Date() < keepOpenUntil { Log.write("focus bounced after the permission prompt; panel stays"); return }
        Log.write("panel lost focus (frontmost: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"), key window: \(NSApp.keyWindow?.title ?? "none"))")
        hide()
    }
}
