import AppKit

/// Draws the app icon (blue rounded square, a screen with a pointer) to a PNG file.
func makeIcon(path: String, size: Int) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(size)
    let inset = s * 0.09
    let body = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let blue = NSColor(red: 0.392, green: 0.525, blue: 0.706, alpha: 1)
    let deep = NSColor(red: 0.290, green: 0.420, blue: 0.620, alpha: 1)
    let white = NSColor(red: 0.95, green: 0.965, blue: 0.985, alpha: 1)
    let bg = NSBezierPath(roundedRect: body, xRadius: body.width * 0.23, yRadius: body.width * 0.23)
    NSGradient(starting: blue, ending: deep)!.draw(in: bg, angle: -90)

    let u = body.width
    func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: body.minX + x * u, y: body.minY + y * u) }
    white.setStroke(); white.setFill()
    // screen
    let screen = NSBezierPath(roundedRect: NSRect(x: body.minX + 0.20 * u, y: body.minY + 0.38 * u, width: 0.60 * u, height: 0.40 * u),
                              xRadius: 0.05 * u, yRadius: 0.05 * u)
    screen.lineWidth = 0.055 * u
    screen.stroke()
    // stand
    let stand = NSBezierPath()
    stand.lineWidth = 0.055 * u
    stand.lineCapStyle = .round
    stand.move(to: p(0.50, 0.37)); stand.line(to: p(0.50, 0.26))
    stand.move(to: p(0.36, 0.25)); stand.line(to: p(0.64, 0.25))
    stand.stroke()
    // pointer
    let a = NSBezierPath()
    a.move(to: p(0.44, 0.70))
    a.line(to: p(0.44, 0.47))
    a.line(to: p(0.50, 0.525))
    a.line(to: p(0.545, 0.44))
    a.line(to: p(0.585, 0.46))
    a.line(to: p(0.54, 0.545))
    a.line(to: p(0.62, 0.55))
    a.close()
    a.fill()
    NSGraphicsContext.current = nil
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
}
