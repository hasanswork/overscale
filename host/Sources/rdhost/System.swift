import AppKit
import ApplicationServices

/// Things the controller can ask the Mac itself to do: lock the screen, restart, power off.
enum SystemCommand: Int32 {
    case lock = 1, restart = 2, powerOff = 3, wake = 4

    func run(input: InputInjector, power: Power) {
        switch self {
        case .wake:
            power.poke()
        case .lock:
            logLine("system: lock the screen (asked by the controller)")
            input.reset()
            SystemCommand.lockScreen(input: input)
        case .restart, .powerOff:
            logLine("system: \(self == .restart ? "restart" : "power off") (asked by the controller)")
            input.reset()
            // loginwindow does this the same way as the Apple menu, without the "are you sure" step.
            // Apps with unsaved changes can still hold it up, as they do from the Apple menu.
            let st = SystemCommand.tellLoginWindow(self == .restart ? "rrst" : "rsdn")
            if st != noErr { logLine("system: macOS refused (\(st)). Allow Overscale Host under Privacy & Security > Automation, then try again.") }
        }
    }

    /// The same lock as Control+Command+Q. Uses the system's own lock call when it is there,
    /// and the key combination otherwise.
    static func lockScreen(input: InputInjector) {
        typealias Fn = @convention(c) () -> Int32
        if let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
           let sym = dlsym(h, "SACLockScreenImmediate") {
            _ = unsafeBitCast(sym, to: Fn.self)()
            return
        }
        input.chord(key: 12, flags: [.maskControl, .maskCommand])      // Q
    }

    static func fourCC(_ s: String) -> AEEventID { s.utf8.reduce(0) { $0 << 8 | AEEventID($1) } }

    static func tellLoginWindow(_ id: String) -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.loginwindow")
        let ev = NSAppleEventDescriptor(eventClass: fourCC("aevt"), eventID: fourCC(id), targetDescriptor: target,
                                        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        do { _ = try ev.sendEvent(options: [.noReply], timeout: 5); return noErr }
        catch { return OSStatus((error as NSError).code) }
    }

    /// Whether macOS will let this app tell loginwindow to restart: 0 yes, -1744 it will ask first,
    /// -1743 refused. Logged at start so a refusal is not a surprise later.
    static func automationStatus() -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.loginwindow")
        return AEDeterminePermissionToAutomateTarget(target.aeDesc, fourCC("aevt"), fourCC("rrst"), false)
    }
}
