import Foundation
import CryptoKit
import AppKit

// File transfer between the PC and this Mac. It runs beside the picture on its own TCP connection
// on the same port (so it goes over Tailscale whenever the picture does), encrypted with keys made
// from the password and fresh random numbers for every connection.
//
// Wire: the PC sends 16 random bytes, the Mac answers 16 random bytes; then frames
// `u32 length | ciphertext | tag(16)` with a nonce that counts up from 0 in each direction.
// First byte of a frame: 1 begin (u64 size, name), 2 data, 3 end, 4 abort, 5 hello,
// 6 clipboard text (UTF-8, at most 1,000,000 bytes),
// 7 copied files or a picture follow (u8: 1 files, 2 picture) as ordinary begin/data/end files,
// 8 that was all of them: put them on this Mac's clipboard.
//
// Clipboard: text copied on one computer is put on the other one's clipboard. Only text copied
// while connected is shared, never what was on the clipboard before, and never items a password
// manager marks as secret.

private struct StreamCipher {
    let key: SymmetricKey
    var n: UInt64 = 0

    init(password: String, info: String, client: Data, host: Data) {
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(password.utf8)),
                                     salt: Data("rdesk-v1".utf8),
                                     info: Data(info.utf8) + client + host, outputByteCount: 32)
    }
    private mutating func nonce() -> ChaChaPoly.Nonce {
        var d = Data(count: 4)
        withUnsafeBytes(of: n.littleEndian) { d.append(contentsOf: $0) }
        n += 1
        return try! ChaChaPoly.Nonce(data: d)
    }
    /// One frame, ready for the wire.
    mutating func seal(_ plain: Data) -> Data {
        let box = try! ChaChaPoly.seal(plain, using: key, nonce: nonce())
        let body = box.ciphertext + box.tag
        var out = Data()
        withUnsafeBytes(of: UInt32(body.count).littleEndian) { out.append(contentsOf: $0) }
        return out + body
    }
    mutating func open(_ body: Data) -> Data? {
        guard body.count >= 16 else { return nil }
        let s = body.startIndex
        guard let box = try? ChaChaPoly.SealedBox(nonce: nonce(), ciphertext: body[s..<(body.endIndex - 16)],
                                                  tag: body[(body.endIndex - 16)...]) else { return nil }
        return try? ChaChaPoly.open(box, using: key)
    }
}

final class FileLink {
    private let port: UInt16
    private let password: String
    private var listenFd: Int32 = -1
    private var fd: Int32 = -1
    private var tx: StreamCipher?
    private let lock = NSLock()
    private let sendQueue = DispatchQueue(label: "files.send")
    private var running = true
    /// Last thing that happened, for the window. Called on any thread.
    var onNote: ((String) -> Void)?
    var onReady: ((Bool) -> Void)?
    var onReceived: ((URL) -> Void)?

    // Clipboard sharing. The two closures are the Mac's clipboard; the loopback test swaps them for files.
    /// Off: nothing copied here is sent, and text from the PC is ignored.
    var clipboardOn: Bool {
        get { lock.lock(); defer { lock.unlock() }; return clipOn }
        set { lock.lock(); clipOn = newValue; lock.unlock() }
    }
    /// (change number, text or nil when it is not shareable text)
    var clipRead: () -> (Int, String?) = {
        let pb = NSPasteboard.general
        let secret = pb.types?.contains { $0.rawValue == "org.nspasteboard.ConcealedType" || $0.rawValue == "org.nspasteboard.TransientType" } ?? false
        return (pb.changeCount, secret ? nil : pb.string(forType: .string))
    }
    var clipWrite: (String) -> Void = { text in
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
    /// Puts files copied on the PC (or one picture file, `picture` true) on this Mac's clipboard.
    var clipWriteItems: ([URL], Bool) -> Bool = { urls, picture in
        let pb = NSPasteboard.general
        if picture {
            guard let u = urls.first, let image = NSImage(contentsOf: u), image.isValid else { return false }
            pb.clearContents()
            return pb.writeObjects([image])
        }
        pb.clearContents()
        return pb.writeObjects(urls.map { $0 as NSURL })
    }
    /// Where files copied on the PC wait to be pasted. Emptied for every new copy.
    static func clipFolder() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Overscale/Copied from the PC")
    }
    private var clipOn = true
    private var clipSeen = 0
    private var clipTimer: DispatchSourceTimer?
    private let clipQueue = DispatchQueue(label: "files.clipboard")
    static let clipMax = 1_000_000

    init(port: UInt16, password: String) {
        self.port = port
        self.password = password
    }

    func start() throws {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { throw NSError(domain: "files", code: 1) }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(s, 4) == 0 else {
            close(s)
            throw NSError(domain: "files", code: 2, userInfo: [NSLocalizedDescriptionKey: "TCP port \(port) is in use"])
        }
        listenFd = s
        clipSeen = clipRead().0
        let timer = DispatchSource.makeTimerSource(queue: clipQueue)
        timer.schedule(deadline: .now() + 0.3, repeating: 0.3)
        timer.setEventHandler { [weak self] in self?.clipTick() }
        timer.resume()
        clipTimer = timer
        let t = Thread { [weak self] in self?.acceptLoop(s) }
        t.name = "files-accept"
        t.start()
    }

    func stop() {
        lock.lock()
        running = false
        let (l, c) = (listenFd, fd)
        listenFd = -1; fd = -1; tx = nil
        lock.unlock()
        clipTimer?.cancel(); clipTimer = nil
        if l >= 0 { shutdown(l, SHUT_RDWR); close(l) }
        if c >= 0 { shutdown(c, SHUT_RDWR) }      // the reader closes it
    }

    private func readFull(_ f: Int32, _ n: Int) -> Data? {
        var out = Data(count: n)
        var got = 0
        while got < n {
            let r = out.withUnsafeMutableBytes { read(f, $0.baseAddress! + got, n - got) }
            if r <= 0 { return nil }
            got += r
        }
        return out
    }

    private func writeAll(_ f: Int32, _ d: Data) -> Bool {
        var sent = 0
        while sent < d.count {
            let r = d.withUnsafeBytes { write(f, $0.baseAddress! + sent, d.count - sent) }
            if r <= 0 { return false }
            sent += r
        }
        return true
    }

    private func readFrame(_ f: Int32, _ rx: inout StreamCipher) -> Data? {
        guard let head = readFull(f, 4) else { return nil }
        let len = head.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard len >= 16, len <= 1 << 20, let body = readFull(f, len) else { return nil }
        return rx.open(body)
    }

    private func acceptLoop(_ s: Int32) {
        while true {
            let c = accept(s, nil, nil)
            if c < 0 {
                lock.lock(); let go = running; lock.unlock()
                if !go { return }
                usleep(200_000)
                continue
            }
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            let t = Thread { [weak self] in self?.serve(c) }
            t.name = "files-rx"
            t.start()
        }
    }

    private func serve(_ c: Int32) {
        defer { close(c) }
        // Handshake. A wrong password fails on the first frame and the connection is dropped.
        var tv = timeval(tv_sec: 8, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        guard let theirs = readFull(c, 16) else { return }
        var mine = Data(count: 16)
        for i in 0..<16 { mine[i] = UInt8.random(in: 0...255) }
        guard writeAll(c, mine) else { return }
        var rx = StreamCipher(password: password, info: "file-c2h", client: theirs, host: mine)
        var txc = StreamCipher(password: password, info: "file-h2c", client: theirs, host: mine)
        guard let hello = readFrame(c, &rx), hello.first == 5 else {
            logLine("files: a connection with the wrong password was dropped")
            return
        }
        guard writeAll(c, txc.seal(Data([5]))) else { return }
        tv = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        lock.lock()
        guard running else { lock.unlock(); return }
        let old = fd
        fd = c
        tx = txc
        lock.unlock()
        if old >= 0 { shutdown(old, SHUT_RDWR) }
        logLine("files: link ready")
        onReady?(true)

        var handle: FileHandle?
        var path: URL?
        var size: UInt64 = 0, got: UInt64 = 0
        var copied: (picture: Bool, urls: [URL])?      // between frames 7 and 8
        func discard() {
            try? handle?.close()
            if let p = path { try? FileManager.default.removeItem(at: p) }
            handle = nil; path = nil
        }
        while let f = readFrame(c, &rx), let kind = f.first {
            let body = f.dropFirst()
            switch kind {
            case 1 where body.count >= 8:
                discard()
                size = body.prefix(8).withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
                got = 0
                let name = String(decoding: body.dropFirst(8), as: UTF8.self)
                var url = FileLink.freeName(name)
                if copied != nil {
                    var clean = (name as NSString).lastPathComponent.replacingOccurrences(of: ":", with: "-")
                    if clean.isEmpty || clean == "." || clean == ".." { clean = "file" }
                    url = FileLink.clipFolder().appendingPathComponent(clean)
                }
                if FileManager.default.createFile(atPath: url.path, contents: nil), let h = try? FileHandle(forWritingTo: url) {
                    handle = h; path = url
                } else {
                    onNote?("Could not save \(name) in Downloads.")
                }
            case 2:
                guard let h = handle, let p = path else { break }
                do { try h.write(contentsOf: body) } catch {
                    onNote?("Could not write the file (disk full?).")
                    discard()
                    break
                }
                let before = got * 100 / max(size, 1)
                got += UInt64(body.count)
                let pct = got * 100 / max(size, 1)
                if pct != before { onNote?("Receiving \(p.lastPathComponent) from the PC… \(pct)%") }
            case 3:
                if let p = path {
                    try? handle?.close()
                    handle = nil; path = nil
                    if copied != nil { copied!.urls.append(p); break }
                    onNote?("Received \(p.lastPathComponent) from the PC. It is in Downloads.")
                    logLine("files: received \(p.path)")
                    onReceived?(p)
                }
            case 4:
                if path != nil { discard(); onNote?("The PC stopped sending the file.") }
            case 7 where body.count >= 1:
                discard()
                let dir = FileLink.clipFolder()
                try? FileManager.default.removeItem(at: dir)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                copied = (body.first == 2, [])
            case 8:
                guard let set = copied else { break }
                copied = nil
                lock.lock()
                let on = clipOn
                var ok = false
                if on, !set.urls.isEmpty {
                    ok = clipWriteItems(set.urls, set.picture)
                    clipSeen = clipRead().0
                }
                lock.unlock()
                let what = set.picture ? "A picture" : (set.urls.count == 1 ? set.urls[0].lastPathComponent : "\(set.urls.count) files")
                if ok {
                    onNote?("\(what) copied on the PC: ready to paste here.")
                    logLine("clipboard: \(set.picture ? "picture" : "\(set.urls.count) file(s)") from the PC")
                } else if on {
                    onNote?("Could not put what was copied on the PC on the clipboard.")
                    logLine("clipboard: could not take \(set.urls.count) item(s) from the PC")
                }
            case 6:
                let text = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
                lock.lock()
                let on = clipOn
                if on {
                    // Written and noted under the lock, so the watcher never takes it for a new copy here.
                    clipWrite(text)
                    clipSeen = clipRead().0
                }
                lock.unlock()
                if on {
                    logLine("clipboard: text from the PC (\(body.count) bytes)")
                }
            default: break
            }
        }
        discard()       // half a file is worse than none
        lock.lock()
        let wasCurrent = fd == c
        if wasCurrent { fd = -1; tx = nil }
        lock.unlock()
        if wasCurrent { onReady?(false) }
    }

    /// A name that is free in Downloads: "report.pdf", then "report (1).pdf", ...
    static func freeName(_ raw: String) -> URL {
        // RD_DOWNLOADS overrides the folder (used by the loopback test).
        let dir = ProcessInfo.processInfo.environment["RD_DOWNLOADS"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
        var name = (raw as NSString).lastPathComponent.replacingOccurrences(of: ":", with: "-")
        if name.isEmpty || name == "." || name == ".." { name = "file" }
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var url = dir.appendingPathComponent(name)
        var i = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent(ext.isEmpty ? "\(base) (\(i))" : "\(base) (\(i)).\(ext)")
            i += 1
        }
        return url
    }

    /// Every 0.3 s: if something new was copied on this Mac while the PC is connected, give it to the PC.
    private func clipTick() {
        lock.lock()
        let (n, text) = clipRead()
        let changed = n != clipSeen
        clipSeen = n        // also while not connected, so an old copy is never sent later
        let ready = fd >= 0 && clipOn
        lock.unlock()
        guard changed, ready, let text, !text.isEmpty else { return }
        let data = Data(text.utf8)
        guard data.count <= FileLink.clipMax else { onNote?("The copied text is too long to share with the PC."); return }
        sendQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let c = self.fd
            var cipher = self.tx
            self.lock.unlock()
            guard c >= 0, cipher != nil else { return }
            if self.writeAll(c, cipher!.seal(Data([6]) + data)) { logLine("clipboard: text to the PC (\(data.count) bytes)") }
            self.lock.lock()
            if self.fd == c { self.tx = cipher }
            self.lock.unlock()
        }
    }

    /// Sends a file to the PC's Downloads folder. Files go one after another.
    func send(_ url: URL) {
        sendQueue.async { [weak self] in self?.sendNow(url) }
    }

    private func sendNow(_ url: URL) {
        let name = url.lastPathComponent
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return }
        if isDir.boolValue { onNote?("\(name) is a folder. Compress it first, then send the zip."); return }
        lock.lock()
        let c = fd
        var cipher = tx
        lock.unlock()
        guard c >= 0, cipher != nil, let h = try? FileHandle(forReadingFrom: url) else {
            onNote?("The PC is not connected for files yet. Try again in a moment.")
            return
        }
        defer { try? h.close() }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.uint64Value ?? 0
        var head = Data([1])
        withUnsafeBytes(of: size.littleEndian) { head.append(contentsOf: $0) }
        head.append(Data(name.utf8))
        var ok = writeAll(c, cipher!.seal(head))
        var sent: UInt64 = 0, last: UInt64 = 101
        while ok {
            guard let chunk = try? h.read(upToCount: 60_000), !chunk.isEmpty else { break }
            ok = writeAll(c, cipher!.seal(Data([2]) + chunk))
            sent += UInt64(chunk.count)
            let pct = sent * 100 / max(size, 1)
            if pct != last { last = pct; onNote?("Sending \(name) to the PC… \(pct)%") }
        }
        if ok { ok = writeAll(c, cipher!.seal(Data([3]))) }
        // Keep the nonce counter: the next file continues where this one stopped.
        lock.lock()
        if fd == c { tx = cipher }
        lock.unlock()
        onNote?(ok ? "Sent \(name). It is in the PC's Downloads folder." : "Sending \(name) stopped: the connection dropped.")
        if ok { logLine("files: sent \(url.path) (\(size) bytes)") }
    }
}

// Tailscale status for the window: is Tailscale on here, and is the link to the PC direct or relayed.
enum Tailscale {
    struct Status { var text = "Tailscale…"; var state = 0 }     // 0 off, 1 on, 2 warn

    static func check(peer: String) -> Status {
        let paths = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
        guard let exe = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return Status(text: "Tailscale not installed", state: 0)
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["status", "--json"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return Status(text: "Tailscale off", state: 0) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              j["BackendState"] as? String == "Running" else { return Status(text: "Tailscale off", state: 0) }
        let me = ((j["Self"] as? [String: Any])?["TailscaleIPs"] as? [String])?.first ?? ""
        let peers = (j["Peer"] as? [String: Any])?.values.compactMap { $0 as? [String: Any] } ?? []
        guard !peer.isEmpty, let pc = peers.first(where: { ($0["TailscaleIPs"] as? [String])?.contains(peer) == true }) else {
            return Status(text: me.isEmpty ? "Tailscale on" : "Tailscale on · \(me)", state: 1)
        }
        if let cur = pc["CurAddr"] as? String, !cur.isEmpty { return Status(text: "Tailscale · direct", state: 1) }
        if let relay = pc["Relay"] as? String, !relay.isEmpty { return Status(text: "Tailscale · relayed (\(relay))", state: 2) }
        return Status(text: "Tailscale on", state: 1)
    }
}
