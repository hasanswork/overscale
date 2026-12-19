import Foundation
import CoreGraphics
import ApplicationServices

/// Turns controller input into macOS events. Needs the Accessibility permission.
final class InputInjector {
    private var bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    private var pos = CGPoint.zero
    private var buttons: Set<Int32> = []
    private var flags: CGEventFlags = []
    private var lastClickAt: UInt64 = 0
    private var lastClickPos = CGPoint.zero
    private var lastClickButton: Int32 = -1
    private var clickCount: Int64 = 1
    /// Windows keys and shortcuts are turned into their Mac equivalents (Ctrl -> Command, so Ctrl+C
    /// copies; plus the list in `shortcut`). Off = every key is sent as typed.
    var ctrlIsCommand = true

    func setDisplay(_ id: CGDirectDisplayID) { bounds = CGDisplayBounds(id) }

    static func trusted(prompt: Bool) -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    func reset() {
        for b in buttons { button(b, down: false) }
        buttons.removeAll()
        flags = []
        pcCtrl = false; pcAlt = false; winAlone = false; altTab = false
    }

    func move(nx: UInt16, ny: UInt16) {
        pos = CGPoint(x: bounds.minX + CGFloat(nx) / 65535 * (bounds.width - 1),
                      y: bounds.minY + CGFloat(ny) / 65535 * (bounds.height - 1))
        let type: CGEventType
        var btn = CGMouseButton.left
        if buttons.contains(0) { type = .leftMouseDragged }
        else if buttons.contains(1) { type = .rightMouseDragged; btn = .right }
        else if buttons.contains(2) { type = .otherMouseDragged; btn = .center }
        else { type = .mouseMoved }
        if let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pos, mouseButton: btn) {
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
    }

    func button(_ b: Int32, down: Bool) {
        let type: CGEventType
        let btn: CGMouseButton
        switch b {
        case 0: type = down ? .leftMouseDown : .leftMouseUp; btn = .left
        case 1: type = down ? .rightMouseDown : .rightMouseUp; btn = .right
        default: type = down ? .otherMouseDown : .otherMouseUp; btn = .center
        }
        if down {
            let now = nowMicros()
            let near = abs(pos.x - lastClickPos.x) < 4 && abs(pos.y - lastClickPos.y) < 4
            clickCount = (b == lastClickButton && near && now - lastClickAt < 500_000) ? clickCount + 1 : 1
            lastClickAt = now; lastClickPos = pos; lastClickButton = b
            buttons.insert(b)
        } else {
            buttons.remove(b)
        }
        if let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pos, mouseButton: btn) {
            e.setIntegerValueField(.mouseEventClickState, value: clickCount)
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
    }

    /// dx, dy in Windows wheel units (120 per notch).
    func scroll(dx: Int32, dy: Int32) {
        let py = Int32(Double(dy) / 120.0 * 60.0)
        let px = Int32(Double(-dx) / 120.0 * 60.0)
        if let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: py, wheel2: px, wheel3: 0) {
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
    }

    // Which Windows modifier keys the PC is holding (as typed there, before any mapping).
    private var pcCtrl = false, pcAlt = false
    private var winAlone = false        // the Windows key went down and nothing else was pressed since
    private var altTab = false          // Alt+Tab is in progress: Alt is acting as Command

    /// Test hook: when set, key events go here instead of to macOS.
    var dryRun: ((CGKeyCode, Bool, CGEventFlags) -> Void)?

    private func post(_ code: CGKeyCode, _ down: Bool) {
        if let d = dryRun { d(code, down, flags); return }
        if let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) {
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
    }

    /// Types one character exactly as given (a letter of the Mac login password sent by the
    /// controller, for example), whatever the Mac's keyboard layout. Never logged.
    func type(scalar: UInt32) {
        guard let u = Unicode.Scalar(scalar) else { return }
        let units = Array(String(Character(u)).utf16)
        if dryRun != nil { dryRun?(0xFFFF, true, []); return }
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
            e.flags = []
            e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            e.post(tap: .cghidEventTap)
        }
    }

    /// One key with modifiers, pressed and released.
    func chord(key: CGKeyCode, flags f: CGEventFlags) {
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else { continue }
            e.flags = f
            e.post(tap: .cghidEventTap)
        }
    }

    private func modifier(_ code: CGKeyCode, _ mask: CGEventFlags, _ down: Bool) {
        if down { flags.insert(mask) } else { flags.remove(mask) }
        post(code, down)
    }

    /// One key event sent with a different set of Mac modifiers than the ones held now; the held
    /// ones are put back straight after. Shift is only ever added, never taken away.
    private func remapped(_ code: CGKeyCode, _ want: CGEventFlags, down: Bool) {
        if !down { post(code, false); return }      // letting a key go needs no modifiers
        let mods: [(CGEventFlags, CGKeyCode)] = [(.maskCommand, 55), (.maskAlternate, 58), (.maskControl, 59)]
        let before = flags
        let addShift = want.contains(.maskShift) && !before.contains(.maskShift)
        for (m, k) in mods where before.contains(m) && !want.contains(m) { modifier(k, m, false) }
        for (m, k) in mods where !before.contains(m) && want.contains(m) { modifier(k, m, true) }
        if addShift { modifier(56, .maskShift, true) }
        post(code, down)
        if addShift { modifier(56, .maskShift, false) }
        for (m, k) in mods where !before.contains(m) && want.contains(m) { modifier(k, m, false) }
        for (m, k) in mods where before.contains(m) && !want.contains(m) { modifier(k, m, true) }
    }

    /// Windows shortcuts whose Mac equivalent is a different key or a different modifier.
    private func shortcut(_ vk: Int32) -> (CGKeyCode, CGEventFlags)? {
        switch (vk, pcCtrl, pcAlt) {
        case (0x25, true, false): return (123, .maskAlternate)              // Ctrl+Left: one word left
        case (0x27, true, false): return (124, .maskAlternate)              // Ctrl+Right: one word right
        case (0x08, true, false): return (51, .maskAlternate)               // Ctrl+Backspace: delete a word
        case (0x2E, true, false): return (117, .maskAlternate)              // Ctrl+Delete: delete the next word
        case (0x24, false, false): return (0, .maskControl)                 // Home: start of the line (Control+A)
        case (0x23, false, false): return (14, .maskControl)                // End: end of the line (Control+E)
        case (0x24, true, false): return (126, .maskCommand)                // Ctrl+Home: top of the document
        case (0x23, true, false): return (125, .maskCommand)                // Ctrl+End: bottom of the document
        case (0x59, true, false): return (6, [.maskCommand, .maskShift])    // Ctrl+Y: redo
        case (0x09, true, false): return (48, .maskControl)                 // Ctrl+Tab: next tab, not the app switcher
        case (0x73, false, true): return (12, .maskCommand)                 // Alt+F4: quit the app
        case (0x25, false, true): return (33, .maskCommand)                 // Alt+Left: back
        case (0x27, false, true): return (30, .maskCommand)                 // Alt+Right: forward
        case (0x74, _, false): return (15, .maskCommand)                    // F5: reload
        default: return nil
        }
    }

    func key(vk: Int32, down: Bool) {
        let isCtrl = vk == 0x11 || vk == 0xA2 || vk == 0xA3
        let isAlt = vk == 0x12 || vk == 0xA4 || vk == 0xA5
        let isWin = vk == 0x5B || vk == 0x5C
        let isShift = vk == 0x10 || vk == 0xA0 || vk == 0xA1
        if isCtrl { pcCtrl = down }
        if isAlt { pcAlt = down }

        if ctrlIsCommand {
            // Print Screen: a picture of the whole Mac screen, saved on the Mac (Command+Shift+3).
            if vk == 0x2C {
                if !down { remapped(20, [.maskCommand, .maskShift], down: true); remapped(20, [.maskCommand, .maskShift], down: false) }
                return
            }
            // Alt+Tab switches apps: Alt acts as Command until it is let go.
            if vk == 0x09, pcAlt, !pcCtrl {
                if down, !altTab {
                    altTab = true
                    modifier(58, .maskAlternate, false)
                    modifier(55, .maskCommand, true)
                }
                post(48, down)
                return
            }
            if isAlt, !down, altTab {
                altTab = false
                modifier(55, .maskCommand, false)
                return
            }
            if !isCtrl && !isAlt && !isWin && !isShift {
                winAlone = false
                if let (code, mods) = shortcut(vk) {
                    remapped(code, mods.union(flags.intersection(.maskShift)), down: down)
                    return
                }
            }
        }

        guard let code = InputInjector.map[vk] else { return }
        var mac = code
        if ctrlIsCommand {
            if vk == 0x11 || vk == 0xA2 { mac = 55 }       // Ctrl  -> Command
            else if vk == 0xA3 { mac = 54 }                 // RCtrl -> right Command
            else if isWin { mac = 59 }                      // Win   -> Control
        }
        let mod: CGEventFlags?
        switch mac {
        case 55, 54: mod = .maskCommand
        case 56, 60: mod = .maskShift
        case 58, 61: mod = .maskAlternate
        case 59, 62: mod = .maskControl
        default: mod = nil
        }
        if let m = mod { if down { flags.insert(m) } else { flags.remove(m) } }
        post(mac, down)

        // The Windows key pressed and let go by itself opens Spotlight, the Mac's Start-menu search.
        if ctrlIsCommand, isWin {
            if down { winAlone = true }
            else if winAlone {
                winAlone = false
                remapped(49, .maskCommand, down: true)
                remapped(49, .maskCommand, down: false)
            }
        } else if ctrlIsCommand, down, mod == nil { winAlone = false }
    }

    /// Windows virtual-key code -> macOS virtual key code (ANSI layout).
    static let map: [Int32: CGKeyCode] = {
        var m: [Int32: CGKeyCode] = [
            0x08: 51, 0x09: 48, 0x0D: 36, 0x10: 56, 0x11: 59, 0x12: 58, 0x14: 57, 0x1B: 53, 0x20: 49,
            0x21: 116, 0x22: 121, 0x23: 119, 0x24: 115, 0x25: 123, 0x26: 126, 0x27: 124, 0x28: 125, 0x2E: 117,
            0x5B: 55, 0x5C: 54, 0xA0: 56, 0xA1: 60, 0xA2: 59, 0xA3: 62, 0xA4: 58, 0xA5: 61,
            0xBA: 41, 0xBB: 24, 0xBC: 43, 0xBD: 27, 0xBE: 47, 0xBF: 44, 0xC0: 50, 0xDB: 33, 0xDC: 42, 0xDD: 30, 0xDE: 39,
            0x70: 122, 0x71: 120, 0x72: 99, 0x73: 118, 0x74: 96, 0x75: 97, 0x76: 98, 0x77: 100, 0x78: 101,
            0x79: 109, 0x7A: 103, 0x7B: 111,
            // numpad
            0x60: 82, 0x61: 83, 0x62: 84, 0x63: 85, 0x64: 86, 0x65: 87, 0x66: 88, 0x67: 89, 0x68: 91, 0x69: 92,
            0x6A: 67, 0x6B: 69, 0x6D: 78, 0x6E: 65, 0x6F: 75,
        ]
        let digits: [CGKeyCode] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]            // 0-9
        for (i, c) in digits.enumerated() { m[0x30 + Int32(i)] = c }
        let letters: [CGKeyCode] = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6] // A-Z
        for (i, c) in letters.enumerated() { m[0x41 + Int32(i)] = c }
        return m
    }()
}
