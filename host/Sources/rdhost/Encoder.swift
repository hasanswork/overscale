import Foundation
import VideoToolbox
import CoreMedia

enum Codec: UInt8 {
    case h264 = 0, hevc = 1
    var name: String { self == .h264 ? "H.264" : "HEVC" }
    var fourcc: CMVideoCodecType { self == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC }
}

struct EncoderBackend {
    let codec: Codec
    let lowLatencyRC: Bool
    let requireHardware: Bool
    var label: String {
        "\(codec.name) \(requireHardware ? "hardware" : "software-allowed")\(lowLatencyRC ? " low-latency-RC" : "")"
    }
}

/// VideoToolbox encoder. Takes the IOSurface-backed NV12 buffers from ScreenCaptureKit
/// directly (no CPU copy of pixels). Tries backends in order and never falls back to
/// software silently: every attempt and the final choice are logged.
final class Encoder {
    private var session: VTCompressionSession?
    private(set) var backend: EncoderBackend
    private(set) var usingHardware = false
    private(set) var failures = 0
    private let width: Int32, height: Int32
    private var fps: Int
    private var bitrate: Int
    private var remaining: [EncoderBackend]

    static func chain(preferred: Codec) -> [EncoderBackend] {
        var c: [EncoderBackend] = []
        if preferred == .hevc {
            c.append(.init(codec: .hevc, lowLatencyRC: true, requireHardware: true))
            c.append(.init(codec: .hevc, lowLatencyRC: false, requireHardware: true))
        }
        c.append(.init(codec: .h264, lowLatencyRC: true, requireHardware: true))
        c.append(.init(codec: .h264, lowLatencyRC: false, requireHardware: true))
        c.append(.init(codec: .h264, lowLatencyRC: false, requireHardware: false))
        return c
    }

    init(width: Int, height: Int, preferred: Codec, fps: Int, bitrate: Int) throws {
        self.width = Int32(width); self.height = Int32(height)
        self.fps = fps; self.bitrate = bitrate
        remaining = Encoder.chain(preferred: preferred)
        backend = remaining[0]
        guard openNext() else {
            throw NSError(domain: "rdhost", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "no usable video encoder"])
        }
    }

    /// Opens the next backend in the chain. Returns false when none is left.
    @discardableResult
    func openNext() -> Bool {
        if let s = session { VTCompressionSessionInvalidate(s); session = nil }
        while !remaining.isEmpty {
            let b = remaining.removeFirst()
            var spec: [CFString: Any] = [:]
            if b.lowLatencyRC { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
            if b.requireHardware { spec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true }
            var s: VTCompressionSession?
            let st = VTCompressionSessionCreate(allocator: nil, width: width, height: height,
                                                codecType: b.codec.fourcc,
                                                encoderSpecification: spec as CFDictionary,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            guard st == noErr, let s else {
                logLine("encoder: \(b.label) not available (status \(st))")
                continue
            }
            session = s
            backend = b
            configure(s)
            // Some encoders (the low-latency one) do not expose this property. The session was
            // created with RequireHardware, so creation succeeding already proves it is hardware.
            let reported = boolProperty(s, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder)
            usingHardware = reported ?? b.requireHardware
            if b.requireHardware && reported == false {
                logLine("encoder: \(b.label) opened but reports no hardware acceleration, skipping")
                VTCompressionSessionInvalidate(s); session = nil
                continue
            }
            VTCompressionSessionPrepareToEncodeFrames(s)
            failures = 0
            logLine("encoder: using \(b.label), hardware=\(usingHardware), \(width)x\(height) @\(fps)fps, \(bitrate / 1000) kbps")
            if !usingHardware { logLine("encoder: WARNING software encoding is active") }
            return true
        }
        return false
    }

    private func set(_ s: VTCompressionSession, _ key: CFString, _ value: CFTypeRef) {
        let st = VTSessionSetProperty(s, key: key, value: value)
        if st != noErr { logLine("encoder: property \(key) rejected (status \(st))") }
    }

    private func boolProperty(_ s: VTCompressionSession, _ key: CFString) -> Bool? {
        var v: CFTypeRef?
        let st = withUnsafeMutablePointer(to: &v) { VTSessionCopyProperty(s, key: key, allocator: nil, valueOut: $0) }
        guard st == noErr, let b = v as? Bool else { return nil }
        return b
    }

    private func configure(_ s: VTCompressionSession) {
        set(s, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(s, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(s, kVTCompressionPropertyKey_ProfileLevel,
            backend.codec == .h264 ? kVTProfileLevel_H264_High_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
        set(s, kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
        set(s, kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        // Keyframes are sent on demand (connect, loss), not on a timer.
        set(s, kVTCompressionPropertyKey_MaxKeyFrameInterval, 360_000 as CFNumber)
        set(s, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 3600 as CFNumber)
        if !backend.lowLatencyRC {
            set(s, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        }
    }

    func matches(width w: Int, height h: Int) -> Bool { Int(width) == w && Int(height) == h }

    /// Ends this encoder. Frames already handed to it still finish.
    func close() {
        if let s = session { VTCompressionSessionInvalidate(s); session = nil }
    }

    func setBitrate(_ bps: Int) {
        guard bps != bitrate, let s = session else { return }
        bitrate = bps
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFNumber)
    }

    func setFps(_ f: Int) {
        guard f != fps, let s = session else { return }
        fps = f
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: f as CFNumber)
    }

    /// `done` gets Annex-B data (parameter sets in front of keyframes), or nil on failure.
    /// `dropped` = the rate controller chose to skip this frame. That is normal under a low bitrate,
    /// not an error: the next frame still decodes, so no keyframe is needed.
    func encode(_ pb: CVPixelBuffer, pts: CMTime, forceKey: Bool, done: @escaping (_ data: Data?, _ isKey: Bool, _ dropped: Bool) -> Void) {
        guard let s = session else { done(nil, false, false); return }
        let props: CFDictionary? = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let codec = backend.codec
        let st = VTCompressionSessionEncodeFrame(s, imageBuffer: pb, presentationTimeStamp: pts,
                                                 duration: .invalid, frameProperties: props,
                                                 infoFlagsOut: nil) { [weak self] status, info, sb in
            if status == noErr, info.contains(.frameDropped) || sb == nil {
                done(nil, false, true)
                return
            }
            guard status == noErr, let sb, let out = Encoder.annexB(sb, codec: codec) else {
                self?.failures += 1
                done(nil, false, false)
                return
            }
            self?.failures = 0
            done(out.0, out.1, false)
        }
        if st != noErr {
            failures += 1
            done(nil, false, false)
        }
    }

    static func annexB(_ sb: CMSampleBuffer, codec: Codec) -> (Data, Bool)? {
        var isKey = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let notSync = arr.first?[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }
        guard let bb = CMSampleBufferGetDataBuffer(sb) else { return nil }
        let len = CMBlockBufferGetDataLength(bb)
        var out = Data(capacity: len + 256)
        let startCode: [UInt8] = [0, 0, 0, 1]
        if isKey, let fd = CMSampleBufferGetFormatDescription(sb) {
            var count = 0
            if codec == .h264 {
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            } else {
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            }
            for i in 0..<count {
                var p: UnsafePointer<UInt8>?
                var size = 0
                let st = codec == .h264
                    ? CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &p,
                        parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                    : CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &p,
                        parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if st == noErr, let p {
                    out.append(contentsOf: startCode)
                    out.append(p, count: size)
                }
            }
        }
        var raw = [UInt8](repeating: 0, count: len)
        guard CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: &raw) == noErr else { return nil }
        var o = 0
        while o + 4 <= len {
            let n = Int(raw[o]) << 24 | Int(raw[o + 1]) << 16 | Int(raw[o + 2]) << 8 | Int(raw[o + 3])
            o += 4
            guard n > 0, o + n <= len else { break }
            out.append(contentsOf: startCode)
            out.append(contentsOf: raw[o..<o + n])
            o += n
        }
        return (out, isKey)
    }
}
