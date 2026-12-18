import AppKit

/// The Mac's current pointer picture. The controller draws it locally at its own mouse position,
/// so the pointer moves with no network delay; the video is captured without a pointer.
struct CursorShape {
    let id: UInt32
    let bw: Int, bh: Int          // bitmap size, pixels
    let hotX: Int, hotY: Int      // hot spot, bitmap pixels, from the top-left
    let lw: Int, lh: Int          // size it has on the Mac's screen, in video pixels
    let rgba: Data                // straight (not premultiplied) alpha, rows top to bottom
}

final class CursorWatcher {
    private var lastHash = 0
    private var nextId: UInt32 = 0
    private(set) var current: CursorShape?

    /// Call on the main thread. `pxPerPoint` = video pixels per screen point. True when the pointer changed.
    func poll(pxPerPoint: CGFloat) -> Bool {
        guard let c = NSCursor.currentSystem else { return false }
        let img = c.image
        let pts = img.size
        guard pts.width >= 1, pts.height >= 1, pts.width <= 128, pts.height <= 128 else { return false }
        let scale: CGFloat = 2
        let bw = Int((pts.width * scale).rounded(.up)), bh = Int((pts.height * scale).rounded(.up))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: bw, pixelsHigh: bh, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: bw * 4, bitsPerPixel: 32),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return false }
        // The context counts in bitmap pixels: fill the whole bitmap. (Drawing at the size in points
        // left the pointer at half size in a corner, away from its hot spot, so clicks missed.)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        img.draw(in: NSRect(x: 0, y: 0, width: bw, height: bh), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let base = rep.bitmapData else { return false }
        var px = [UInt8](UnsafeBufferPointer(start: base, count: bw * bh * 4))
        var hasher = Hasher()
        hasher.combine(px); hasher.combine(c.hotSpot.x); hasher.combine(c.hotSpot.y)
        let h = hasher.finalize()
        if h == lastHash, current != nil { return false }
        lastHash = h
        for i in stride(from: 0, to: px.count, by: 4) {        // premultiplied -> straight alpha
            let a = Int(px[i + 3])
            if a > 0 && a < 255 {
                px[i] = UInt8(min(255, Int(px[i]) * 255 / a))
                px[i + 1] = UInt8(min(255, Int(px[i + 1]) * 255 / a))
                px[i + 2] = UInt8(min(255, Int(px[i + 2]) * 255 / a))
            }
        }
        nextId &+= 1
        current = CursorShape(id: nextId, bw: bw, bh: bh,
                              hotX: Int(c.hotSpot.x * scale), hotY: Int(c.hotSpot.y * scale),
                              lw: max(1, Int((pts.width * pxPerPoint).rounded())),
                              lh: max(1, Int((pts.height * pxPerPoint).rounded())),
                              rgba: Data(px))
        return true
    }
}
