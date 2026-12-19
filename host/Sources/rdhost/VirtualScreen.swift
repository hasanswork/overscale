import Foundation
import CoreGraphics
import ObjectiveC

/// Gives a Mac that has no monitor a screen in the shape of the PC's screen, so the picture
/// fills the PC's screen with no black bars. A Mac without a monitor shows a stand-in
/// 1920 × 1080 screen of its own; while a screen made here exists, macOS uses it instead, and
/// goes back to its stand-in when this one is removed.
///
/// Uses CGVirtualDisplay, which is part of macOS but not of its public interface, so every step
/// is looked up at run time and a missing piece only means the screen keeps its usual shape.
final class VirtualScreen {
    private var display: NSObject?
    private(set) var size: (w: Int, h: Int)?
    static let vendor: UInt32 = 0x4F53

    /// True when the Mac's only screen is its stand-in or one made here: the only case where
    /// changing the shape is safe. With a real monitor attached nothing is changed.
    static func allowed() -> Bool {
        var n: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        guard CGGetOnlineDisplayList(8, &ids, &n) == .success, n == 1 else { return false }
        let d = ids[0]
        let virt: UInt32 = 0x76697274      // "virt"
        return CGDisplayIsBuiltin(d) == 0 && (CGDisplayModelNumber(d) == virt || CGDisplayVendorNumber(d) == vendor)
    }

    static func mainSize() -> (w: Int, h: Int) {
        let d = CGMainDisplayID()
        if let m = CGDisplayCopyDisplayMode(d) { return (m.pixelWidth, m.pixelHeight) }
        let b = CGDisplayBounds(d)
        return (Int(b.width), Int(b.height))
    }

    /// The screen shape to use for a PC whose screen is pw × ph: 1920 wide, the PC's proportions.
    /// nil = the Mac's usual 1920 × 1080.
    static func target(pcWidth pw: Int, pcHeight ph: Int) -> (w: Int, h: Int)? {
        guard pw >= 640, ph >= 480 else { return nil }
        let aspect = min(2.4, max(1.25, Double(pw) / Double(ph)))
        let h = Int((1920 / aspect / 2).rounded()) * 2
        return abs(h - 1080) <= 8 ? nil : (1920, h)
    }

    @discardableResult
    func make(width w: Int, height h: Int) -> Bool {
        remove()
        guard let Desc = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let Sett = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let Mode = NSClassFromString("CGVirtualDisplayMode"), let Disp = NSClassFromString("CGVirtualDisplay") else {
            logLine("screen: this macOS has no virtual display support, keeping the usual shape")
            return false
        }
        let selD = NSSelectorFromString("initWithDescriptor:")
        let selM = NSSelectorFromString("initWithWidth:height:refreshRate:")
        let selA = NSSelectorFromString("applySettings:")
        guard let impD = class_getMethodImplementation(Disp, selD), Disp.instancesRespond(to: selD),
              let impM = class_getMethodImplementation(Mode, selM), Mode.instancesRespond(to: selM),
              let impA = class_getMethodImplementation(Disp, selA), Disp.instancesRespond(to: selA) else {
            logLine("screen: virtual display interface has changed, keeping the usual shape")
            return false
        }
        let desc = Desc.init()
        desc.setValue("Overscale", forKey: "name")
        desc.setValue(UInt(w), forKey: "maxPixelsWide")
        desc.setValue(UInt(h), forKey: "maxPixelsHigh")
        desc.setValue(CGSize(width: 520, height: 520 * Double(h) / Double(w)), forKey: "sizeInMillimeters")
        desc.setValue(VirtualScreen.vendor, forKey: "vendorID")
        desc.setValue(UInt32(1), forKey: "productID")
        desc.setValue(UInt32(1), forKey: "serialNum")
        desc.setValue(DispatchQueue.main, forKey: "queue")
        typealias InitDesc = @convention(c) (AnyObject, Selector, AnyObject) -> AnyObject?
        typealias InitMode = @convention(c) (AnyObject, Selector, UInt, UInt, Double) -> AnyObject?
        typealias Apply = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let alloc = NSSelectorFromString("alloc")
        guard let rawD = (Disp as AnyObject).perform(alloc)?.takeUnretainedValue(),
              let d = unsafeBitCast(impD, to: InitDesc.self)(rawD, selD, desc) as? NSObject,
              let rawM = (Mode as AnyObject).perform(alloc)?.takeUnretainedValue(),
              let mode = unsafeBitCast(impM, to: InitMode.self)(rawM, selM, UInt(w), UInt(h), 60) else {
            logLine("screen: macOS would not make a \(w)x\(h) screen")
            return false
        }
        let sett = Sett.init()
        sett.setValue(0, forKey: "hiDPI")
        sett.setValue([mode], forKey: "modes")
        guard unsafeBitCast(impA, to: Apply.self)(d, selA, sett) else {
            logLine("screen: macOS refused the \(w)x\(h) shape")
            return false
        }
        // init hands back an object this code owns, but a call through a C function pointer makes
        // Swift take a second hold on it; give that one back, or the screen would never go away.
        Unmanaged.passUnretained(d).release()
        display = d
        size = (w, h)
        logLine("screen: the Mac's screen is now \(w)x\(h), the shape of the PC's screen")
        return true
    }

    func remove() {
        guard display != nil else { return }
        display = nil
        size = nil
        logLine("screen: back to the Mac's usual screen")
    }
}
