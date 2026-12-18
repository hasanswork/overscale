import Foundation
import CryptoKit

// Wire protocol v1. All integers little-endian. See PROTOCOL.md.
enum Pkt {
    static let hello: UInt8 = 1
    static let helloAck: UInt8 = 2
    static let video: UInt8 = 3
    static let input: UInt8 = 4
    static let ping: UInt8 = 5
    static let pong: UInt8 = 6
    static let feedback: UInt8 = 7
    static let bye: UInt8 = 8
    static let cursor: UInt8 = 9
}

let protocolVersion: UInt16 = 2
let maxFragmentPayload = 1200

struct W {
    var d = Data()
    mutating func u8(_ v: UInt8) { d.append(v) }
    mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
}

struct R {
    let b: [UInt8]
    var o = 0
    var ok = true
    init(_ d: Data) { b = [UInt8](d) }
    private mutating func take(_ n: Int) -> UInt64 {
        guard o + n <= b.count else { ok = false; return 0 }
        var v: UInt64 = 0
        for i in 0..<n { v |= UInt64(b[o + i]) << UInt64(8 * i) }
        o += n
        return v
    }
    mutating func u8() -> UInt8 { UInt8(truncatingIfNeeded: take(1)) }
    mutating func u16() -> UInt16 { UInt16(truncatingIfNeeded: take(2)) }
    mutating func u32() -> UInt32 { UInt32(truncatingIfNeeded: take(4)) }
    mutating func u64() -> UInt64 { take(8) }
    mutating func i32() -> Int32 { Int32(bitPattern: u32()) }
}

/// ChaCha20-Poly1305 on every datagram. Keys come from the shared password
/// (HKDF-SHA256), one key per direction. Wire: nonce(12) | ciphertext | tag(16).
/// Nonce = 4 random bytes chosen at start-up + 64-bit packet counter.
final class Sealer {
    private let txKey: SymmetricKey
    private let rxKey: SymmetricKey
    private var prefix = [UInt8](repeating: 0, count: 4)
    private var counter: UInt64 = 0
    private let lock = NSLock()

    init(password: String, isHost: Bool) {
        let ikm = SymmetricKey(data: Data(password.utf8))
        func key(_ info: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: Data("rdesk-v1".utf8),
                                   info: Data(info.utf8), outputByteCount: 32)
        }
        txKey = key(isHost ? "h2c" : "c2h")
        rxKey = key(isHost ? "c2h" : "h2c")
        for i in 0..<4 { prefix[i] = UInt8.random(in: 0...255) }
    }

    func seal(_ plain: Data) -> Data {
        lock.lock()
        counter += 1
        let c = counter
        lock.unlock()
        var n = Data(prefix)
        withUnsafeBytes(of: c.littleEndian) { n.append(contentsOf: $0) }
        let box = try! ChaChaPoly.seal(plain, using: txKey, nonce: try! ChaChaPoly.Nonce(data: n))
        return n + box.ciphertext + box.tag
    }

    func open(_ pkt: Data) -> Data? {
        guard pkt.count >= 28 else { return nil }
        let s = pkt.startIndex
        guard let nonce = try? ChaChaPoly.Nonce(data: pkt[s..<s + 12]),
              let box = try? ChaChaPoly.SealedBox(nonce: nonce,
                                                  ciphertext: pkt[(s + 12)..<(pkt.endIndex - 16)],
                                                  tag: pkt[(pkt.endIndex - 16)...])
        else { return nil }
        return try? ChaChaPoly.open(box, using: rxKey)
    }
}

@inline(__always) func nowMicros() -> UInt64 {
    // Same time base as mach_absolute_time / the CoreMedia host clock.
    clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000
}

func logLine(_ s: String) {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "HH:mm:ss.SSS"
    let line = "[\(f.string(from: Date()))] \(s)"
    print(line)
    LogFile.write(line)
}

/// The app also keeps its log in ~/Library/Logs/Overscale/host.log (started afresh each launch and
/// whenever it passes 5 MB), so a problem can be looked up afterwards. The command-line tool does not.
enum LogFile {
    private static let lock = NSLock()
    private static var written = 0
    private static let handle: FileHandle? = {
        guard Bundle.main.bundleIdentifier != nil, ProcessInfo.processInfo.environment["OVERSCALE_DEMO"] == nil else { return nil }
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/Overscale")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("host.log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return try? FileHandle(forWritingTo: url)
    }()
    static func write(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        guard let h = handle else { return }
        if written > 5_000_000 { h.truncateFile(atOffset: 0); h.seek(toFileOffset: 0); written = 0 }
        let d = Data((line + "\n").utf8)
        h.write(d)
        written += d.count
    }
}
