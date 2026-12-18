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
    /// Windows Ctrl -> macOS Command (so Ctrl+C copies). Off = Ctrl stays Control.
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

    func key(vk: Int32, down: Bool) {
        guard let code = InputInjector.map[vk] else { return }
        var mac = code
        if ctrlIsCommand {
            if vk == 0x11 || vk == 0xA2 { mac = 55 }       // Ctrl  -> Command
            else if vk == 0xA3 { mac = 54 }                 // RCtrl -> right Command
            else if vk == 0x5B || vk == 0x5C { mac = 59 }   // Win   -> Control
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
        if let e = CGEvent(keyboardEventSource: nil, virtualKey: mac, keyDown: down) {
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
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
