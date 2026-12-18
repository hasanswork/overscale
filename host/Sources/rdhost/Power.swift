import Foundation
import IOKit.pwr_mgt

/// Keeps the Mac's screen on while a controller is connected, and wakes it when one connects or
/// sends input. A sleeping screen gives the capture nothing to send, so the PC shows a blank picture.
final class Power {
    private var hold: IOPMAssertionID = 0
    private var holding = false
    private var lastPoke: UInt64 = 0
    private let lock = NSLock()

    /// On: the screen does not sleep or start the screen saver from idleness (so it does not lock
    /// from idleness either). Off: the Mac's own settings apply again.
    func keepAwake(_ on: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard on != holding else { return }
        if on {
            let r = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                "Overscale: a controller is connected" as CFString, &hold)
            holding = r == kIOReturnSuccess
            logLine(holding ? "power: keeping the screen on while the controller is connected" : "power: could not keep the screen on (\(r))")
        } else {
            IOPMAssertionRelease(hold)
            holding = false
            logLine("power: screen may sleep again")
        }
    }

    /// Counts as someone using the Mac: wakes a sleeping screen. At most once every 5 seconds.
    func poke() {
        let now = nowMicros()
        lock.lock()
        let due = now - lastPoke > 5_000_000
        if due { lastPoke = now }
        lock.unlock()
        guard due else { return }
        var id: IOPMAssertionID = 0
        if IOPMAssertionDeclareUserActivity("Overscale: controller input" as CFString, kIOPMUserActiveLocal, &id) == kIOReturnSuccess {
            IOPMAssertionRelease(id)
        }
    }
}
