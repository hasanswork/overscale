import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreGraphics

/// ScreenCaptureKit capture of the main display, delivered as NV12 IOSurface buffers.
/// The window server only delivers a frame when the screen changed, so an idle
/// desktop costs nothing.
final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "rd.capture", qos: .userInteractive)
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var onStop: ((Error) -> Void)?
    private(set) var width = 0
    private(set) var height = 0
    private(set) var displayID: CGDirectDisplayID = 0
    private(set) var pxPerPoint: CGFloat = 1
    private var config: SCStreamConfiguration?
    private var nativeW = 0, nativeH = 0, pointsW = 1
    private var lastStatus = -1

    private static func fit(_ w: Int, _ h: Int, _ maxWidth: Int) -> (Int, Int) {
        let (fw, fh) = w > maxWidth ? (maxWidth, h * maxWidth / w) : (w, h)
        return (fw & ~1, fh & ~1)
    }

    /// Changes the picture size while capturing (the window server scales on the GPU). Frames of the
    /// old size may still arrive for a moment. Returns true when the size changed.
    @discardableResult
    func resize(maxWidth: Int) -> Bool {
        let (w, h) = Capture.fit(nativeW, nativeH, maxWidth)
        guard w != width || h != height, let s = stream, let c = config else { return false }
        width = w; height = h
        pxPerPoint = CGFloat(w) / CGFloat(pointsW)
        c.width = w; c.height = h
        s.updateConfiguration(c) { e in if let e { logLine("capture: resize failed: \(e.localizedDescription)") } }
        logLine("capture: picture size now \(w)x\(h)")
        return true
    }

    func start(fps: Int, maxWidth: Int) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw NSError(domain: "rdhost", code: 2, userInfo: [NSLocalizedDescriptionKey: "no display found"])
        }
        displayID = display.displayID
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        nativeW = mode?.pixelWidth ?? display.width
        nativeH = mode?.pixelHeight ?? display.height
        pointsW = max(1, display.width)
        (width, height) = Capture.fit(nativeW, nativeH, maxWidth)   // scaling is done by the window server on the GPU
        pxPerPoint = CGFloat(width) / CGFloat(pointsW)

        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        // Slightly shorter than one frame: an exact 1/fps interval makes the window server skip
        // frames whenever a refresh arrives a hair early. The display refresh still caps the rate.
        cfg.minimumFrameInterval = CMTime(value: 10, timescale: CMTimeScale(fps * 11))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange   // NV12, the encoder's native input
        cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        cfg.queueDepth = 5
        cfg.showsCursor = false      // the controller draws the pointer itself (see Cursor.swift)
        cfg.capturesAudio = false

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        config = cfg
        logLine("capture: ScreenCaptureKit display \(display.displayID), \(width)x\(height), up to \(fps) fps, NV12")
    }

    /// Ends the current stream without telling anyone, to start again on another screen.
    func halt() {
        guard let s = stream else { return }
        stream = nil
        s.stopCapture { _ in }
    }

    func stop() {
        guard let s = stream else { return }
        stream = nil
        onFrame = nil
        onStop = nil
        s.stopCapture { _ in }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = arr.first?[.status] as? Int else { return }
        // Idle (nothing changed) and complete alternate all the time; the other states are worth a line.
        if raw != lastStatus, raw != SCFrameStatus.idle.rawValue, lastStatus != SCFrameStatus.idle.rawValue || raw != SCFrameStatus.complete.rawValue {
            let names = [0: "complete", 1: "idle", 2: "blank", 3: "suspended", 4: "started", 5: "stopped"]
            logLine("capture: frames are now \(names[raw] ?? "state \(raw)")")
        }
        lastStatus = raw
        guard SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        onFrame?(pb, CMSampleBufferGetPresentationTimeStamp(sb))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        logLine("capture: stopped with error: \(error.localizedDescription)")
        guard stream === self.stream else { return }
        self.stream = nil
        onStop?(error)
    }
}
