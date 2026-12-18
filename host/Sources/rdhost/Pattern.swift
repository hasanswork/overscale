import AppKit

/// A window with constant motion, so benchmarks have something that changes every frame.
final class PatternView: NSView {
    var t = 0.0
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        let n = 24
        for i in 0..<n {
            let phase = t * 1.7 + Double(i) * 0.4
            let x = (sin(phase) * 0.5 + 0.5) * (bounds.width - 80)
            let y = CGFloat(i) / CGFloat(n) * bounds.height
            NSColor(hue: CGFloat((Double(i) / Double(n) + t * 0.1).truncatingRemainder(dividingBy: 1)),
                    saturation: 0.9, brightness: 1, alpha: 1).setFill()
            NSRect(x: x, y: y, width: 80, height: bounds.height / CGFloat(n) - 2).fill()
        }
        let s = String(format: "%.3f", t) as NSString
        s.draw(at: NSPoint(x: 20, y: 20), withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 48, weight: .bold),
                                                            .foregroundColor: NSColor.white])
    }
}

func runPattern(seconds: Int) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let w = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1280, height: 720),
                     styleMask: [.titled], backing: .buffered, defer: false)
    w.title = "rdhost test pattern"
    let v = PatternView(frame: w.contentLayoutRect)
    w.contentView = v
    w.level = .floating
    w.orderFrontRegardless()
    let start = Date()
    Timer.scheduledTimer(withTimeInterval: 1.0 / 120.0, repeats: true) { _ in
        v.t = Date().timeIntervalSince(start)
        v.needsDisplay = true
        if v.t > Double(seconds) { exit(0) }
    }
    app.run()
    exit(0)
}
