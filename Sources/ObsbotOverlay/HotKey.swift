import AppKit
import Carbon.HIToolbox
import ObsbotKit

/// A global shortcut: Carbon virtual key code + Carbon modifier mask.
struct Shortcut: Equatable {
    var keyCode: UInt32
    var modifiers: UInt32   // cmdKey | optionKey | controlKey | shiftKey

    static let `default` = Shortcut(keyCode: UInt32(kVK_ANSI_C),
                                    modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey))

    // MARK: persistence

    static func load() -> Shortcut {
        let d = UserDefaults.standard
        guard d.object(forKey: "hotkeyKeyCode") != nil else { return .default }
        return Shortcut(keyCode: UInt32(d.integer(forKey: "hotkeyKeyCode")),
                        modifiers: UInt32(d.integer(forKey: "hotkeyModifiers")))
    }

    func save() {
        let d = UserDefaults.standard
        if self == .default {
            d.removeObject(forKey: "hotkeyKeyCode"); d.removeObject(forKey: "hotkeyModifiers")
        } else {
            d.set(Int(keyCode), forKey: "hotkeyKeyCode"); d.set(Int(modifiers), forKey: "hotkeyModifiers")
        }
    }

    // MARK: conversion from AppKit

    init(keyCode: UInt32, modifiers: UInt32) { self.keyCode = keyCode; self.modifiers = modifiers }

    init(event: NSEvent) {
        keyCode = UInt32(event.keyCode)
        let f = event.modifierFlags
        var m: UInt32 = 0
        if f.contains(.control) { m |= UInt32(controlKey) }
        if f.contains(.option) { m |= UInt32(optionKey) }
        if f.contains(.shift) { m |= UInt32(shiftKey) }
        if f.contains(.command) { m |= UInt32(cmdKey) }
        modifiers = m
    }

    /// At least one of ⌃ ⌥ ⌘ (shift alone would steal ordinary typing).
    var hasRequiredModifier: Bool { modifiers & UInt32(controlKey | optionKey | cmdKey) != 0 }

    var cocoaModifiers: NSEvent.ModifierFlags {
        var f: NSEvent.ModifierFlags = []
        if modifiers & UInt32(controlKey) != 0 { f.insert(.control) }
        if modifiers & UInt32(optionKey) != 0 { f.insert(.option) }
        if modifiers & UInt32(shiftKey) != 0 { f.insert(.shift) }
        if modifiers & UInt32(cmdKey) != 0 { f.insert(.command) }
        return f
    }

    // MARK: display

    /// e.g. "⌃⌥⇧⌘C", in Apple's modifier order.
    var display: String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s + keyName
    }

    var keyName: String {
        if let special = Self.specialKeys[Int(keyCode)] { return special }
        return Self.character(for: keyCode)?.uppercased() ?? "key \(keyCode)"
    }

    /// Key equivalent for the menu item ("" if the key has no printable form).
    var menuKeyEquivalent: String {
        if let f = Self.functionKeys[Int(keyCode)] { return String(UnicodeScalar(UInt16(f))!) }
        switch Int(keyCode) {
        case kVK_Return: return "\r"
        case kVK_Tab: return "\t"
        case kVK_Space: return " "
        default: return Self.character(for: keyCode)?.lowercased() ?? ""
        }
    }

    private static let specialKeys: [Int: String] = [
        kVK_Return: "↩", kVK_Tab: "⇥", kVK_Space: "Space", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_Escape: "⎋", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18",
        kVK_F19: "F19", kVK_F20: "F20",
    ]

    private static let functionKeys: [Int: Int] = [
        kVK_LeftArrow: NSLeftArrowFunctionKey, kVK_RightArrow: NSRightArrowFunctionKey,
        kVK_UpArrow: NSUpArrowFunctionKey, kVK_DownArrow: NSDownArrowFunctionKey,
        kVK_F1: NSF1FunctionKey, kVK_F2: NSF2FunctionKey, kVK_F3: NSF3FunctionKey, kVK_F4: NSF4FunctionKey,
        kVK_F5: NSF5FunctionKey, kVK_F6: NSF6FunctionKey, kVK_F7: NSF7FunctionKey, kVK_F8: NSF8FunctionKey,
        kVK_F9: NSF9FunctionKey, kVK_F10: NSF10FunctionKey, kVK_F11: NSF11FunctionKey, kVK_F12: NSF12FunctionKey,
    ]

    /// The character this key types on the current keyboard layout, without modifiers.
    private static func character(for keyCode: UInt32) -> String? {
        guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        var dead: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var len = 0
        let status = data.withUnsafeBytes { raw -> OSStatus in
            let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress!
            return UCKeyTranslate(layout, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                  OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &len, &chars)
        }
        guard status == noErr, len > 0 else { return nil }
        let s = String(utf16CodeUnits: chars, count: len)
        return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : s
    }
}

/// System-wide hotkey via Carbon RegisterEventHotKey. Needs no Accessibility permission.
/// The shortcut can be changed at runtime; the old one is unregistered first.
final class HotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void
    private(set) var shortcut: Shortcut?
    var isSuspended = false   // true while the recorder is open: presses are ignored

    init(action: @escaping () -> Void) {
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let st = InstallEventHandler(GetApplicationEventTarget(), { _, _, refcon in
            let me = Unmanaged<HotKey>.fromOpaque(refcon!).takeUnretainedValue()
            if !me.isSuspended { me.action() }
            return noErr
        }, 1, &spec, ctx, &handler)
        if st != noErr { Log.write("hotkey: InstallEventHandler failed \(st)") }
    }

    deinit {
        unregister()
        if let handler { RemoveEventHandler(handler) }
    }

    /// Register `s`, unregistering any previous shortcut first. Returns the OSStatus;
    /// eventHotKeyExistsErr (-9878) means another app already owns the combination.
    @discardableResult
    func register(_ s: Shortcut) -> OSStatus {
        unregister()
        let id = EventHotKeyID(signature: OSType(0x4F425354) /* 'OBST' */, id: 1)
        var newRef: EventHotKeyRef?
        let status = RegisterEventHotKey(s.keyCode, s.modifiers, id, GetApplicationEventTarget(), 0, &newRef)
        if status == noErr { ref = newRef; shortcut = s }
        Log.write("hotkey \(s.display) register status: \(status)" + (status == noErr ? " (ok)" : " (FAILED)"))
        return status
    }

    func unregister() {
        if let ref {
            UnregisterEventHotKey(ref)
            Log.write("hotkey \(shortcut?.display ?? "?") unregistered")
        }
        ref = nil
        shortcut = nil
    }
}
