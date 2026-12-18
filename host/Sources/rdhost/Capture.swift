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

    func start(fps: Int, maxWidth: Int) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw NSError(domain: "rdhost", code: 2, userInfo: [NSLocalizedDescriptionKey: "no display found"])
        }
        displayID = display.displayID
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        var w = mode?.pixelWidth ?? display.width
        var h = mode?.pixelHeight ?? display.height
        if w > maxWidth {            // scaling is done by the window server on the GPU
            h = h * maxWidth / w
            w = maxWidth
        }
        width = w & ~1
        pxPerPoint = CGFloat(w) / CGFloat(max(1, display.width))
        height = h & ~1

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
        logLine("capture: ScreenCaptureKit display \(display.displayID), \(width)x\(height), up to \(fps) fps, NV12")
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
              let raw = arr.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        onFrame?(pb, CMSampleBufferGetPresentationTimeStamp(sb))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        logLine("capture: stopped with error: \(error.localizedDescription)")
        onStop?(error)
    }
}
