import Foundation
import IOKit

struct ClientReport {
    var rttUs: UInt32 = 0
    var lossPct: Double = 0
    var decodeUs: UInt32 = 0
    var renderUs: UInt32 = 0
    var e2eUs: UInt32 = 0
    var queue: UInt8 = 0
    var kbps: UInt32 = 0
    var fps: Double = 0
}

struct Snapshot {
    var captureFps = 0.0, sentFps = 0.0
    var capLatAvgMs = 0.0, capLatP95Ms = 0.0
    var encAvgMs = 0.0, encP95Ms = 0.0
    var mbps = 0.0
    var dropped = 0, skipped = 0, encodeFailures = 0, keyframes = 0, badPackets = 0
    var cpuPct = 0.0, gpuPct: Int? = nil, memMB = 0.0
    var client = ClientReport()
}

/// Counters for the live diagnostics line and the benchmark summary. Everything here is measured.
final class Stats {
    private let lock = NSLock()
    private var capLat: [UInt64] = [], encLat: [UInt64] = []
    private var captured = 0, sent = 0, bytes = 0
    private var dropped = 0, skipped = 0, encFail = 0, keyframes = 0, bad = 0
    private var client = ClientReport()
    private var lastCpu = Stats.cpuSeconds()
    private var lastAt = nowMicros()
    // whole-run totals (benchmark summary)
    private(set) var allCapLat: [UInt64] = [], allEncLat: [UInt64] = []
    private(set) var totalCaptured = 0, totalSent = 0, totalBytes = 0, totalDropped = 0, totalEncFail = 0
    private(set) var perSecondFps: [Double] = []
    private(set) var cpuSamples: [Double] = [], gpuSamples: [Int] = []

    func capturedFrame(latencyUs: UInt64) { lock.lock(); captured += 1; capLat.append(latencyUs); lock.unlock() }
    func encodedFrame(latencyUs: UInt64, bytes n: Int, key: Bool) {
        lock.lock(); sent += 1; bytes += n; encLat.append(latencyUs); if key { keyframes += 1 }; lock.unlock()
    }
    func droppedFrame() { lock.lock(); dropped += 1; lock.unlock() }
    func skippedFrame() { lock.lock(); skipped += 1; lock.unlock() }
    func encodeFailed() { lock.lock(); encFail += 1; lock.unlock() }
    func badPacket() { lock.lock(); bad += 1; lock.unlock() }
    func clientReport(_ r: ClientReport) { lock.lock(); client = r; lock.unlock() }

    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6
             + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
    }

    static func memoryMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// Whole-GPU utilisation as the driver reports it (all processes), or nil if not exposed.
    static func gpuPercent() -> Int? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        var best: Int?
        while true {
            let e = IOIteratorNext(it)
            if e == 0 { break }
            defer { IOObjectRelease(e) }
            if let p = IORegistryEntryCreateCFProperty(e, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any], let u = p["Device Utilization %"] as? Int {
                best = max(best ?? 0, u)
            }
        }
        return best
    }

    static func pct(_ a: [UInt64], _ p: Double) -> Double {
        guard !a.isEmpty else { return 0 }
        let s = a.sorted()
        return Double(s[min(s.count - 1, Int(Double(s.count) * p))]) / 1000
    }
    static func avg(_ a: [UInt64]) -> Double { a.isEmpty ? 0 : Double(a.reduce(0, +)) / Double(a.count) / 1000 }

    func tick() -> Snapshot {
        let now = nowMicros()
        let cpu = Stats.cpuSeconds()
        lock.lock()
        let dt = max(0.001, Double(now - lastAt) / 1e6)
        var s = Snapshot()
        s.captureFps = Double(captured) / dt
        s.sentFps = Double(sent) / dt
        s.capLatAvgMs = Stats.avg(capLat); s.capLatP95Ms = Stats.pct(capLat, 0.95)
        s.encAvgMs = Stats.avg(encLat); s.encP95Ms = Stats.pct(encLat, 0.95)
        s.mbps = Double(bytes) * 8 / dt / 1e6
        s.dropped = dropped; s.skipped = skipped; s.encodeFailures = encFail; s.keyframes = keyframes; s.badPackets = bad
        s.cpuPct = (cpu - lastCpu) / dt * 100
        s.client = client
        allCapLat += capLat; allEncLat += encLat
        totalCaptured += captured; totalSent += sent; totalBytes += bytes; totalDropped += dropped; totalEncFail += encFail
        perSecondFps.append(s.sentFps)
        capLat.removeAll(keepingCapacity: true); encLat.removeAll(keepingCapacity: true)
        captured = 0; sent = 0; bytes = 0; dropped = 0; skipped = 0; encFail = 0; keyframes = 0; bad = 0
        lastAt = now; lastCpu = cpu
        lock.unlock()
        s.gpuPct = Stats.gpuPercent()
        s.memMB = Stats.memoryMB()
        cpuSamples.append(s.cpuPct)
        if let g = s.gpuPct { gpuSamples.append(g) }
        return s
    }
}
