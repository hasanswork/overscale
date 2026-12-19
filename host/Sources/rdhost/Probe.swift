import Foundation
import VideoToolbox
import CoreMedia

/// Test controller that runs on a Mac: connects like the Windows controller does, reassembles
/// and hardware-decodes the stream, sends feedback, and reports measured latencies.
/// Used to verify the host and the wire protocol without a Windows machine.
final class Probe {
    let udp: UDP
    let sealer: Sealer
    var server = sockaddr_in()
    let seconds: Int
    let lock = NSLock()

    var token: UInt64 = 0
    var codec = Codec.h264
    var clockOffset: Int64 = 0          // host clock - local clock, microseconds
    var rttUs: UInt32 = 0
    var bestRtt: UInt32 = .max

    struct Partial { var parts: [Data?]; var got = 0; var key = false; var pts: UInt64 = 0; var cap: Int32 = 0; var enc: UInt32 = 0 }
    var partial: [UInt32: Partial] = [:]
    var lastComplete: UInt32 = 0
    var waitingForKey = true

    var session: VTDecompressionSession?
    var format: CMVideoFormatDescription?

    // interval + totals
    var got = 0, lost = 0, bytes = 0, decoded = 0, decodeErrors = 0
    var netLat: [UInt64] = [], decLat: [UInt64] = [], e2eLat: [UInt64] = [], capLat: [UInt64] = [], encLat: [UInt64] = []
    var totalGot = 0, totalLost = 0, totalBytes = 0, keyRequests = 0
    var iGot = 0, iLost = 0, iBytes = 0
    var iDec: [UInt64] = [], iE2e: [UInt64] = []
    var fpsPerSecond: [Double] = []
    var secGot = 0, secBytes = 0
    var capOffsetSum: Int64 = 0

    init(target: String, password: String, seconds: Int) throws {
        udp = try UDP(port: 0)
        sealer = Sealer(password: password, isHost: false)
        self.seconds = seconds
        let parts = target.split(separator: ":")
        server.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        server.sin_family = sa_family_t(AF_INET)
        server.sin_port = (UInt16(parts.count > 1 ? String(parts[1]) : "47800") ?? 47800).bigEndian
        inet_pton(AF_INET, String(parts[0]), &server.sin_addr)
    }

    func localHostTime() -> UInt64 { UInt64(Int64(nowMicros()) + clockOffset) }

    func run() {
        let nonce = UInt64.random(in: 1...UInt64.max)
        // Test of a slow connection: RD_SIM_KBPS (link speed) and RD_SIM_DELAY_MS (delay one way).
        // Packets wait in a 300 KB queue like a home router's, and are lost when it is full.
        let env = ProcessInfo.processInfo.environment
        let simBps = Double(env["RD_SIM_KBPS"] ?? "") .map { $0 * 1000 }
        let simDelay = UInt64(env["RD_SIM_DELAY_MS"] ?? "0").map { $0 * 1000 } ?? 0
        var simQueue: [(UInt64, Data)] = []
        var linkFree: UInt64 = 0, queued = 0
        let simLock = NSLock()
        let rx = Thread { [unowned self] in
            while true {
                guard let (d, _) = self.udp.recv() else { continue }
                guard let bps = simBps else { self.handle(d); continue }
                let now = nowMicros()
                simLock.lock()
                if queued + d.count > 300_000 { simLock.unlock(); continue }     // queue full: lost
                linkFree = max(now, linkFree) + UInt64(Double(d.count + 40) * 8 / bps * 1e6)
                simQueue.append((linkFree + simDelay, d)); queued += d.count
                simLock.unlock()
            }
        }
        rx.start()
        if simBps != nil {
            Thread { [unowned self] in
                while true {
                    let now = nowMicros()
                    simLock.lock()
                    var due: [Data] = []
                    while let f = simQueue.first, f.0 <= now { due.append(f.1); simQueue.removeFirst(); queued -= f.1.count }
                    simLock.unlock()
                    due.forEach { self.handle($0) }
                    usleep(500)
                }
            }.start()
            print("simulated link: \(Int(simBps! / 1000)) kbps, \(simDelay / 1000) ms each way")
        }
        let quality = UInt8(env["RD_QUALITY"] ?? "0") ?? 0
        let start = nowMicros()
        var lastFeedback = start, lastPing: UInt64 = 0, lastSecond = start
        while nowMicros() - start < UInt64(seconds) * 1_000_000 {
            let now = nowMicros()
            lock.lock()
            let tok = token
            lock.unlock()
            if tok == 0 {
                var w = W(); w.u8(Pkt.hello); w.u16(protocolVersion); w.u64(nonce)
                // RD_SCREEN=1920x1200: pretend to be a PC with that screen (the Mac's screen takes its shape).
                let scr = (env["RD_SCREEN"] ?? "").split(separator: "x").compactMap { UInt16($0) }
                if quality != 0 || scr.count == 2 { w.u8(3); w.u8(quality == 0 ? 3 : quality) }
                if scr.count == 2 { w.u16(scr[0]); w.u16(scr[1]) }
                udp.send(sealer.seal(w.d), to: server)
                usleep(100_000)
                continue
            }
            if now - lastPing > 250_000 {
                lastPing = now
                var w = W(); w.u8(Pkt.ping); w.u64(tok); w.u64(now)
                if quality != 0 { w.u8(60); w.u8(quality) }
                udp.send(sealer.seal(w.d), to: server)
            }
            if now - lastFeedback > 250_000 {
                let dt = Double(now - lastFeedback) / 1e6
                lastFeedback = now
                lock.lock()
                var w = W()
                w.u8(Pkt.feedback); w.u64(tok); w.u32(lastComplete)
                w.u16(UInt16(min(iGot, 65535))); w.u16(UInt16(min(iLost, 65535)))
                w.u8(waitingForKey ? 1 : 0); w.u8(0)
                w.u32(rttUs)
                w.u32(UInt32(Stats.avg(iDec) * 1000)); w.u32(0); w.u32(UInt32(Stats.avg(iE2e) * 1000))
                w.u32(UInt32(Double(iBytes) * 8 / dt / 1000))
                w.u16(UInt16(Double(iGot) / dt * 10))
                if waitingForKey { keyRequests += 1 }
                iGot = 0; iLost = 0; iBytes = 0; iDec.removeAll(); iE2e.removeAll()
                lock.unlock()
                udp.send(sealer.seal(w.d), to: server)
            }
            if now - lastSecond >= 1_000_000 {
                lock.lock()
                fpsPerSecond.append(Double(secGot) / (Double(now - lastSecond) / 1e6))
                if simBps != nil {
                    let recent = e2eLat.suffix(max(1, secGot))
                    print(String(format: "  second %2d: %2d frames, delay %4.0f ms, received %.2f Mbps", fpsPerSecond.count, secGot,
                                 recent.isEmpty ? 0 : Double(recent.reduce(0, +)) / Double(recent.count) / 1000, Double(secBytes) * 8 / 1e6))
                }
                secGot = 0; secBytes = 0
                lock.unlock()
                lastSecond = now
            }
            usleep(5_000)
        }
        var w = W(); w.u8(Pkt.bye); w.u64(token)
        udp.send(sealer.seal(w.d), to: server)
        summary()
    }

    func handle(_ pkt: Data) {
        guard let plain = sealer.open(pkt), !plain.isEmpty else { return }
        var r = R(plain)
        switch r.u8() {
        case Pkt.helloAck:
            _ = r.u16(); _ = r.u64()
            let tok = r.u64(), w = r.u16(), h = r.u16(), fps = r.u8(), c = r.u8()
            guard r.ok else { return }
            lock.lock()
            if token == 0 { print("connected: \(w)x\(h) @\(fps)fps, \(Codec(rawValue: c)?.name ?? "?")") }
            token = tok; codec = Codec(rawValue: c) ?? .h264
            lock.unlock()
        case Pkt.pong:
            let cts = r.u64(), hts = r.u64()
            guard r.ok else { return }
            let now = nowMicros()
            let rtt = UInt32(min(now - cts, UInt64(UInt32.max)))
            lock.lock()
            rttUs = rtt
            if rtt <= bestRtt {     // the lowest-delay sample gives the best clock offset
                bestRtt = rtt
                clockOffset = Int64(hts) + Int64(rtt / 2) - Int64(now)
            }
            lock.unlock()
        case Pkt.video:
            let fid = r.u32(), idx = Int(r.u16()), total = Int(r.u16()), flags = r.u8()
            let pts = r.u64(), cap = r.i32(), enc = r.u32()
            guard r.ok, total > 0, idx < total else { return }
            let payload = plain.subdata(in: (plain.startIndex + r.o)..<plain.endIndex)
            lock.lock()
            iBytes += payload.count; totalBytes += payload.count; secBytes += payload.count
            var p = partial[fid] ?? Partial(parts: Array(repeating: nil, count: total))
            if p.parts[idx] == nil { p.parts[idx] = payload; p.got += 1 }
            p.key = flags & 1 != 0; p.pts = pts; p.cap = cap; p.enc = enc
            if p.got < total { partial[fid] = p; lock.unlock(); return }
            partial[fid] = nil
            // frame complete
            let arrival = localHostTime()
            if lastComplete != 0, fid > lastComplete + 1 {
                let gap = Int(fid - lastComplete - 1)
                iLost += gap; totalLost += gap
                waitingForKey = true        // references are broken until the next keyframe
            }
            for k in partial.keys where k < fid { partial[k] = nil }
            guard fid > lastComplete else { lock.unlock(); return }
            lastComplete = fid
            iGot += 1; totalGot += 1; secGot += 1
            capOffsetSum += Int64(p.cap); encLat.append(UInt64(p.enc))
            let sentAt = UInt64(max(0, Int64(p.pts) + Int64(p.cap) + Int64(p.enc)))
            netLat.append(arrival > sentAt ? arrival - sentAt : 0)
            if p.key { waitingForKey = false }
            let skip = waitingForKey
            lock.unlock()
            if skip { return }
            var data = Data()
            for part in p.parts { data.append(part!) }
            decode(data, pts: p.pts)
        default: break
        }
    }

    // MARK: hardware decode (VideoToolbox), to prove the stream is valid and time it

    func nalUnits(_ d: Data) -> [Data] {
        let b = [UInt8](d)
        var starts: [(Int, Int)] = []      // (start code position, payload position)
        var i = 0
        while i + 3 < b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 0, b[i + 3] == 1 { starts.append((i, i + 4)); i += 4 } else { i += 1 }
        }
        var out: [Data] = []
        for (n, s) in starts.enumerated() {
            let end = n + 1 < starts.count ? starts[n + 1].0 : b.count
            out.append(Data(b[s.1..<end]))
        }
        return out
    }

    func decode(_ annexB: Data, pts: UInt64) {
        let t0 = nowMicros()
        var params: [Data] = []
        var avcc = Data()
        for n in nalUnits(annexB) {
            guard let first = n.first else { continue }
            let isParam = codec == .h264 ? [7, 8].contains(first & 0x1F) : [32, 33, 34].contains((first >> 1) & 0x3F)
            if isParam { params.append(n); continue }
            var len = UInt32(n.count).bigEndian
            withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
            avcc.append(n)
        }
        if !params.isEmpty {
            var fd: CMVideoFormatDescription?
            let arrays = params.map { [UInt8]($0) }
            let ptrs = arrays.map { UnsafePointer<UInt8>(UnsafeMutablePointer<UInt8>.allocate(capacity: $0.count)) }
            for (i, a) in arrays.enumerated() { UnsafeMutablePointer(mutating: ptrs[i]).initialize(from: a, count: a.count) }
            let sizes = arrays.map { $0.count }
            if codec == .h264 {
                CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: ptrs.count,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
            } else {
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: ptrs.count,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fd)
            }
            ptrs.forEach { UnsafeMutablePointer(mutating: $0).deallocate() }
            if let fd, format == nil || !CMFormatDescriptionEqual(fd, otherFormatDescription: format!) {
                format = fd
                if let s = session { VTDecompressionSessionInvalidate(s) }
                session = nil
                let spec = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
                let st = VTDecompressionSessionCreate(allocator: nil, formatDescription: fd, decoderSpecification: spec,
                                                      imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
                if st != noErr { print("decoder: create failed \(st)") }
                else { VTSessionSetProperty(session!, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue) }
            }
        }
        guard let session, let format, !avcc.isEmpty else { return }
        var bb: CMBlockBuffer?
        let n = avcc.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n, blockAllocator: nil,
                customBlockSource: nil, offsetToData: 0, dataLength: n, flags: 0, blockBufferOut: &bb) == noErr, let bb else { return }
        avcc.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: n) }
        var sb: CMSampleBuffer?
        var size = n
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: bb, formatDescription: format, sampleCount: 1,
                sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size,
                sampleBufferOut: &sb) == noErr, let sb else { return }
        let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { [unowned self] status, _, image, _, _ in
            let done = nowMicros()
            self.lock.lock()
            if status == noErr, image != nil {
                self.decoded += 1
                self.decLat.append(done - t0); self.iDec.append(done - t0)
                let hostNow = UInt64(Int64(done) + self.clockOffset)
                let e2e = hostNow > pts ? hostNow - pts : 0
                self.e2eLat.append(e2e); self.iE2e.append(e2e)
            } else {
                self.decodeErrors += 1
                self.waitingForKey = true
            }
            self.lock.unlock()
        }
        if st != noErr { lock.lock(); decodeErrors += 1; waitingForKey = true; lock.unlock() }
    }

    func summary() {
        lock.lock()
        func row(_ a: [UInt64]) -> [String: Double] {
            ["avg": Stats.avg(a), "p50": Stats.pct(a, 0.5), "p95": Stats.pct(a, 0.95), "p99": Stats.pct(a, 0.99)]
        }
        let secs = fpsPerSecond.dropFirst()        // first second includes connecting
        let mean = secs.isEmpty ? 0 : secs.reduce(0, +) / Double(secs.count)
        let sd = secs.isEmpty ? 0 : (secs.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(secs.count)).squareRoot()
        let result: [String: Any] = [
            "frames_received": totalGot, "frames_lost": totalLost, "frames_decoded": decoded, "decode_errors": decodeErrors,
            "keyframe_requests": keyRequests,
            "fps_mean": (mean * 10).rounded() / 10, "fps_stddev": (sd * 10).rounded() / 10,
            "avg_mbps": Double(totalBytes) * 8 / Double(max(1, seconds)) / 1e6,
            "rtt_ms": Double(bestRtt == .max ? 0 : bestRtt) / 1000,
            "capture_handover_vs_display_time_ms_avg": totalGot > 0 ? Double(capOffsetSum) / Double(totalGot) / 1000 : 0,
            "encode_latency_ms": row(encLat),
            "network_latency_ms": row(netLat), "decode_latency_ms": row(decLat),
            "host_display_time_to_decoded_ms": row(e2eLat),
        ]
        lock.unlock()
        if let d = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]),
           let txt = String(data: d, encoding: .utf8) {
            print("PROBE RESULT\n\(txt)")
        }
    }
}
