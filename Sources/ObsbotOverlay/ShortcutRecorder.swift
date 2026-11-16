import AppKit
import Carbon.HIToolbox
import SwiftUI
import ObsbotKit

/// "Change Shortcut…" window: press a new combination to replace the global hotkey.
/// While it is open the hotkey is unregistered, so pressing the current combination is
/// recorded instead of toggling the overlay.
final class ShortcutRecorder: NSObject, NSWindowDelegate {
    final class Model: ObservableObject {
        @Published var current: String = ""
        @Published var live: String = ""        // modifiers currently held
        @Published var message: String = "Press the new shortcut."
        @Published var isError = false
    }

    private let hotKey: HotKey
    private let onChange: (Shortcut) -> Void
    private let model = Model()
    private var window: NSWindow?
    private var monitor: Any?
    private var previous: Shortcut = .default
    private var finished = false

    init(hotKey: HotKey, onChange: @escaping (Shortcut) -> Void) {
        self.hotKey = hotKey
        self.onChange = onChange
    }

    var isOpen: Bool { window != nil }

    func open() {
        if let window { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil); return }
        previous = hotKey.shortcut ?? Shortcut.load()
        finished = false
        model.current = previous.display
        model.live = ""
        model.message = "Press the new shortcut. It needs ⌃, ⌥ or ⌘."
        model.isError = false
        hotKey.isSuspended = true
        hotKey.unregister()   // so the current combination can be pressed and recorded

        let view = RecorderView(model: model,
                                reset: { [weak self] in self?.apply(.default) },
                                cancel: { [weak self] in self?.close() })
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 170),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Change Shortcut"
        w.contentView = NSHostingView(rootView: view)
        w.isReleasedWhenClosed = false
        w.level = .floating
        w.delegate = self
        w.center()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)

        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] e in
            guard let self, e.window === self.window else { return e }
            if e.type == .flagsChanged {
                var s = Shortcut(event: e); s.keyCode = UInt32.max
                self.model.live = s.modifiersOnly
                return e
            }
            if e.keyCode == UInt16(kVK_Escape) && e.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                self.close(); return nil
            }
            self.apply(Shortcut(event: e))
            return nil   // swallow: nothing else in the window reacts to the recorded keys
        }
        Log.write("shortcut recorder opened (current \(previous.display))")
    }

    /// Validate, register and persist. Also used by `--debug-set-shortcut`.
    @discardableResult
    func apply(_ s: Shortcut) -> Bool {
        if !isOpen { previous = hotKey.shortcut ?? Shortcut.load() }
        guard s.hasRequiredModifier else {
            model.message = "\(s.display) has no ⌃, ⌥ or ⌘. Add one of them."
            model.isError = true
            Log.write("shortcut \(s.display) rejected: needs ⌃, ⌥ or ⌘")
            return false
        }
        if let used = Self.systemShortcutConflict(s) {
            model.message = "\(s.display) is a macOS shortcut (\(used)). Try another one, or free it in System Settings › Keyboard › Keyboard Shortcuts."
            model.isError = true
            Log.write("shortcut \(s.display) rejected: used by macOS (\(used))")
            if !isOpen { hotKey.register(previous) }
            return false
        }
        let status = hotKey.register(s)
        if status != noErr {
            model.message = status == OSStatus(eventHotKeyExistsErr)
                ? "\(s.display) is already used by another app. Try another one."
                : "\(s.display) could not be registered (error \(status)). Try another one."
            model.isError = true
            if !isOpen { hotKey.register(previous) }   // debug path: put the old one back
            return false
        }
        s.save()
        finished = true
        Log.write("shortcut changed to \(s.display)")
        onChange(s)
        close()
        return true
    }

    /// macOS does not report a clash with another app's Carbon hotkey (RegisterEventHotKey
    /// succeeds anyway), but the system's own shortcuts can be checked.
    static func systemShortcutConflict(_ s: Shortcut) -> String? {
        var arr: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&arr) == noErr, let list = arr?.takeRetainedValue() as? [[String: Any]] else { return nil }
        for entry in list {
            guard (entry[kHISymbolicHotKeyEnabled as String] as? Bool) == true,
                  let code = entry[kHISymbolicHotKeyCode as String] as? Int,
                  let mods = entry[kHISymbolicHotKeyModifiers as String] as? Int else { continue }
            // symbolic hotkey modifiers use the Carbon mask; ignore extra bits like fn
            let mask = cmdKey | optionKey | controlKey | shiftKey
            if UInt32(code) == s.keyCode && UInt32(mods & mask) == s.modifiers { return "enabled system shortcut" }
        }
        return nil
    }

    func close() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if !finished {
            hotKey.register(previous)   // cancelled: restore the old shortcut
            Log.write("shortcut recorder cancelled; kept \(previous.display)")
        }
        hotKey.isSuspended = false
        let w = window
        window = nil
        w?.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) { if window != nil { close() } }
}

private extension Shortcut {
    var modifiersOnly: String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s
    }
}

private struct RecorderView: View {
    @ObservedObject var model: ShortcutRecorder.Model
    let reset: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Current:").foregroundStyle(.secondary)
                Text(model.current).font(.system(size: 13, weight: .semibold).monospaced())
            }
            Text(model.live.isEmpty ? "…" : model.live + "…")
                .font(.system(size: 24, weight: .medium).monospaced())
                .frame(maxWidth: .infinity, minHeight: 34)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
            Text(model.message)
                .font(.system(size: 12))
                .foregroundStyle(model.isError ? Color.orange : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Reset to \(Shortcut.default.display)", action: reset)
                Spacer()
                Text("esc cancels").font(.system(size: 11)).foregroundStyle(.tertiary)
                Button("Cancel", action: cancel)
            }
        }
        .padding(16)
        .frame(width: 380)
    }
}
