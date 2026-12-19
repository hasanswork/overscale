import Foundation
import CoreMedia
import CoreVideo
import CoreGraphics

setvbuf(stdout, nil, _IOLBF, 0)

struct Config {
    var port: UInt16 = 47800
    var fps = 60
    var startMbps = 1.5
    var minMbps = 0.3
    var maxMbps = 30.0
    /// nil = automatic: HEVC when the controller can decode it in hardware, else H.264.
    var fitScreen = true   // a Mac without a monitor takes the shape of the PC's screen
    var codec: Codec? = nil
    var password = ""
    var bench = 0            // seconds; capture+encode with no controller, then print a summary
    var maxWidth = 2560
    var ctrlIsCommand = true
    var jsonOut = ""
    var probe = ""         // host:port, run as a test controller
    var pattern = 0        // seconds, show a moving test window
    var seconds = 10
}

func parseArgs() -> Config {
    var c = Config()
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        func val() -> String { it.next() ?? "" }
        switch a {
        case "--port": c.port = UInt16(val()) ?? c.port
        case "--fps": c.fps = max(5, min(120, Int(val()) ?? c.fps))
        case "--mbps": c.startMbps = Double(val()) ?? c.startMbps
        case "--min-mbps": c.minMbps = Double(val()) ?? c.minMbps
        case "--max-mbps": c.maxMbps = Double(val()) ?? c.maxMbps
        case "--codec": let v = val().lowercased(); c.codec = v == "hevc" ? .hevc : (v == "h264" ? .h264 : nil)
        case "--password": c.password = val()
        case "--bench": c.bench = Int(val()) ?? 10
        case "--max-width": c.maxWidth = Int(val()) ?? c.maxWidth
        case "--keep-ctrl": c.ctrlIsCommand = false
        case "--no-fit-screen": c.fitScreen = false
        case "--json": c.jsonOut = val()
        case "--probe": c.probe = val()
        case "--pattern": c.pattern = Int(val()) ?? 10
        case "--seconds": c.seconds = Int(val()) ?? 10
        case "-h", "--help":
            print("""
            rdhost - macOS remote desktop host
              --port N         UDP port (default 47800)
              --password X     shared password (default: a random one is printed)
              --fps N          capture rate (default 60)
              --mbps N         starting bitrate (default 12); --min-mbps / --max-mbps set the adaptive range
              --codec auto|h264|hevc   (default auto: HEVC when the PC can decode it in hardware)
              --max-width N    scale down wider displays on the GPU (default 2560)
              --keep-ctrl      do not map Windows Ctrl to macOS Command
              --bench SECS     measure capture + encode with no controller, then exit
              --json PATH      write the benchmark summary as JSON
              --probe IP:PORT  act as a test controller against a running host (use with --password, --seconds)
              --pattern SECS   show a moving test window (gives benchmarks constant screen motion)
            """)
            exit(0)
        default: print("unknown option \(a)"); exit(2)
        }
    }
    c.startMbps = min(max(c.startMbps, c.minMbps), c.maxMbps)
    return c
}

final class Host {
    let cfg: Config
    let udp: UDP
    let sealer: Sealer
    let capture = Capture()
    var encoder: Encoder!
    let input = InputInjector()
    let stats = Stats()
    let lock = NSLock()
    let timerQueue = DispatchQueue(label: "rd.timer")
    var timers: [DispatchSourceTimer] = []

    // session state (guarded by lock)
    var client: sockaddr_in?
    var clientNonce: UInt64 = 0
    var token: UInt64 = 0
    var lastHeard: UInt64 = 0
    var lastInputSeq: UInt32 = 0
    var frameId: UInt32 = 0
    var needKey = true
    var inflight = 0
    let power = Power()
    let screen = VirtualScreen()
    var reshaping = false           // the Mac's screen is changing shape: no controller is answered meanwhile
    var idleSince: UInt64 = 0
    var lockObservers: [NSObjectProtocol] = []
    /// After a big screen change (a new window, an app switch): until this time, send fewer frames
    /// so each one gets several times the data and the picture clears in a few sharp steps.
    var boostUntil: UInt64 = 0
    var frameBytesAvg = 0.0
    static let boostFps = 10
    var lastAccepted: UInt64 = 0
    var lastBuffer: CVPixelBuffer?
    // adaptive state
    var targetBps: Int
    var targetFps: Int
    var minRtt: UInt32 = .max
    var rttWindowMin: UInt32 = .max     // lowest delay in the last 20 s, so a slower new route is learned
    var rttWindowAt: UInt64 = 0
    var paceOwedUs = 0.0
    var delayRun = 0                    // reports in a row with raised delay
    var fullRateSharp = true            // frames get enough data to stay sharp at the full rate
    var lastDecrease: UInt64 = 0
    var lastIncrease: UInt64 = 0
    var benchStart: UInt64 = 0
    var lastKeyAt: UInt64 = 0
    lazy var userFps = cfg.fps      // limit chosen on the PC
    var quality = 0                 // 0 = not chosen, 1 = quick response, 2 = high quality
    lazy var minBps = Int(cfg.minMbps * 1e6)
    lazy var maxBps = Int(cfg.maxMbps * 1e6)
    var ready = false
    var running = true
    let cursor = CursorWatcher()
    var cursorTimer: DispatchSourceTimer?
    var cursorSentAt: UInt64 = 0
    var cursorSentTo: UInt64 = 0      // session token the current picture was last sent to
    /// Called once a second with fresh numbers: (snapshot, controller connected, controller address).
    var onReport: ((Snapshot, Bool, String) -> Void)?
    /// Called when the host cannot continue. The command-line tool exits; the app shows the message.
    var onFatal: ((String) -> Void)?

    init(cfg: Config) throws {
        self.cfg = cfg
        udp = try UDP(port: cfg.port)
        sealer = Sealer(password: cfg.password, isHost: true)
        targetBps = Int(cfg.startMbps * 1e6)
        targetFps = cfg.fps
        input.ctrlIsCommand = cfg.ctrlIsCommand
    }

    func start() async throws {
        capture.onFrame = { [unowned self] pb, pts in self.onFrame(pb, pts) }
        capture.onStop = { [weak self] _ in self?.restartCapture(attempt: 1) }
        watchLock()
        try await capture.start(fps: cfg.fps, maxWidth: cfg.maxWidth)
        input.setDisplay(capture.displayID)
        encoder = try Encoder(width: capture.width, height: capture.height, preferred: cfg.codec ?? .hevc,
                              fps: cfg.fps, bitrate: targetBps)
        benchStart = nowMicros()
        markReady()

        let recvThread = Thread { [weak self] in
            while let me = self, me.running {
                if let (d, from) = me.udp.recv() { me.handle(d, from) } else { usleep(2000) }
            }
        }
        recvThread.qualityOfService = .userInteractive
        recvThread.start()

        // The pointer picture is read on the main thread (AppKit), 30 times a second.
        let ct = DispatchSource.makeTimerSource(queue: .main)
        ct.schedule(deadline: .now() + 0.1, repeating: 0.033)
        ct.setEventHandler { [weak self] in self?.cursorTick() }
        ct.resume()
        cursorTimer = ct
        every(0.05) { [weak self] in self?.housekeeping() }
        every(1.0) { [weak self] in self?.report() }
    }

    /// Sends the pointer picture when it changes, to a new controller, and again every 1.5 s
    /// (the packets are not acknowledged, so repeating heals a loss).
    func cursorTick() {
        guard running else { return }
        let changed = cursor.poll(pxPerPoint: capture.pxPerPoint)
        lock.lock()
        let c = client, tok = token
        lock.unlock()
        if changed, cursorSentAt == 0, let sh = cursor.current {
            logLine("cursor: sending the pointer picture to the controller (\(sh.bw)x\(sh.bh) px); the video carries no pointer")
        }
        guard let c, let shape = cursor.current else { return }
        let now = nowMicros()
        guard changed || tok != cursorSentTo || now - cursorSentAt > 1_500_000 else { return }
        cursorSentAt = now
        cursorSentTo = tok
        let chunk = 1100
        let total = (shape.rgba.count + chunk - 1) / chunk
        for i in 0..<total {
            var w = W()
            w.u8(Pkt.cursor); w.u32(shape.id); w.u16(UInt16(i)); w.u16(UInt16(total))
            w.u16(UInt16(shape.bw)); w.u16(UInt16(shape.bh)); w.u16(UInt16(shape.hotX)); w.u16(UInt16(shape.hotY))
            w.u16(UInt16(shape.lw)); w.u16(UInt16(shape.lh))
            let a = shape.rgba.startIndex + i * chunk
            w.d.append(shape.rgba[a..<min(a + chunk, shape.rgba.endIndex)])
            udp.send(sealer.seal(w.d), to: c)
        }
    }

    /// macOS can end the capture (locking, a display change, the window server restarting). Start
    /// it again rather than stop sharing; give up only after two minutes of failed tries.
    func restartCapture(attempt: Int) {
        lock.lock(); let on = running && !reshaping; lock.unlock()
        guard on else { return }
        let size = capture.width
        Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: attempt == 1 ? 300_000_000 : 2_000_000_000)
            do {
                try await self.capture.start(fps: self.cfg.fps, maxWidth: size)
                self.input.setDisplay(self.capture.displayID)
                self.matchEncoder()
                self.askKey()
                logLine("capture: running again (try \(attempt))")
            } catch {
                logLine("capture: restart try \(attempt) failed: \(error.localizedDescription)")
                if attempt >= 60 { self.fail("Screen capture stopped and could not be started again: \(error.localizedDescription)") }
                else { self.restartCapture(attempt: attempt + 1) }
            }
        }
    }

    func askKey() { lock.lock(); needKey = true; lock.unlock() }

    /// After the screen changed size: an encoder for the new size.
    func matchEncoder() {
        lock.lock()
        let current: Encoder? = encoder
        let bps = targetBps
        lock.unlock()
        guard let current, !current.matches(width: capture.width, height: capture.height),
              let fresh = try? Encoder(width: capture.width, height: capture.height, preferred: current.backend.codec, fps: cfg.fps, bitrate: bps) else { return }
        lock.lock()
        encoder = fresh
        needKey = true
        lock.unlock()
        current.close()
    }

    /// Gives the Mac's screen the shape of the PC's screen (or its usual shape, `to` nil), then
    /// captures that screen. Controllers are not answered until it is done; they keep asking.
    func reshape(to target: (w: Int, h: Int)?) {
        Task { [weak self] in
            guard let self else { return }
            let want = target ?? (1920, 1080)
            await MainActor.run {
                if let t = target { self.screen.make(width: t.w, height: t.h) } else { self.screen.remove() }
            }
            // macOS takes a moment to switch screens.
            for _ in 0..<30 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                let now = VirtualScreen.mainSize()
                if target == nil ? self.screen.size == nil && now.h != 0 && CGDisplayVendorNumber(CGMainDisplayID()) != VirtualScreen.vendor
                                 : now.w == want.w && now.h == want.h { break }
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
            self.capture.halt()
            for attempt in 1...5 {
                do {
                    try await self.capture.start(fps: self.cfg.fps, maxWidth: self.cfg.maxWidth)
                    break
                } catch {
                    logLine("capture: start on the new screen, try \(attempt): \(error.localizedDescription)")
                    try? await Task.sleep(nanoseconds: 700_000_000)
                }
            }
            self.input.setDisplay(self.capture.displayID)
            self.matchEncoder()
            self.endReshape()
        }
    }
    func endReshape() { lock.lock(); reshaping = false; needKey = true; lock.unlock() }

    /// Notes locking and unlocking in the log, and sends a whole fresh picture after each.
    func watchLock() {
        let dc = DistributedNotificationCenter.default()
        for (name, text) in [("com.apple.screenIsLocked", "the Mac was locked"), ("com.apple.screenIsUnlocked", "the Mac was unlocked")] {
            lockObservers.append(dc.addObserver(forName: Notification.Name(name), object: nil, queue: nil) { [weak self] _ in
                logLine("lock: \(text)")
                guard let self else { return }
                self.power.poke()
                self.lock.lock(); self.needKey = true; self.lock.unlock()
            })
        }
    }

    func fail(_ msg: String) {
        logLine(msg)
        guard running else { return }
        if let f = onFatal { f(msg) } else { exit(1) }
    }

    /// Stops sharing: no more capture, the port is closed, held keys and buttons are released.
    func stop() {
        lock.lock()
        running = false
        ready = false
        client = nil
        lastBuffer = nil
        lock.unlock()
        timers.forEach { $0.cancel() }
        DispatchQueue.main.async { [screen] in screen.remove() }
        timers.removeAll()
        cursorTimer?.cancel()
        cursorTimer = nil
        capture.stop()
        udp.close()
        input.reset()
    }

    func markReady() { lock.lock(); ready = true; lock.unlock() }

    func every(_ s: Double, _ f: @escaping () -> Void) {
        let t = DispatchSource.makeTimerSource(queue: timerQueue)
        t.schedule(deadline: .now() + s, repeating: s)
        t.setEventHandler(handler: f)
        t.resume()
        timers.append(t)
    }

    // MARK: video path

    func onFrame(_ pb: CVPixelBuffer, _ pts: CMTime) {
        let now = nowMicros()
        let ptsUs = UInt64(max(0, CMTimeConvertScale(pts, timescale: 1_000_000, method: .default).value))
        // ScreenCaptureKit stamps a frame with its display time, and usually hands it over a few
        // milliseconds before that moment, so this offset is signed.
        let capLat = Int64(now) - Int64(ptsUs)
        stats.capturedFrame(latencyUs: UInt64(max(0, capLat)))
        lock.lock()
        lastBuffer = pb
        guard ready, client != nil || cfg.bench > 0 else { lock.unlock(); return }
        // Right after a size change the window server can still hand over a frame of the old size.
        if CVPixelBufferGetWidth(pb) != capture.width { lock.unlock(); return }
        let wantFps = now < boostUntil ? min(targetFps, userFps, Host.boostFps) : min(targetFps, userFps)
        if wantFps < cfg.fps, now - lastAccepted < UInt64(900_000 / wantFps) {
            lock.unlock(); stats.skippedFrame(); return
        }
        // Backpressure: never queue behind the encoder. A late frame is worth less than the next one.
        if inflight >= 2 { lock.unlock(); stats.droppedFrame(); return }
        lastAccepted = now
        inflight += 1
        // At most two keyframes a second: they are large, and a burst of them causes the very
        // loss that asks for the next one.
        let key = needKey && now - lastKeyAt > 500_000
        if key { needKey = false; lastKeyAt = now }
        lock.unlock()
        submit(pb, pts: pts, ptsUs: ptsUs, capLat: capLat, key: key)
    }

    func submit(_ pb: CVPixelBuffer, pts: CMTime, ptsUs: UInt64, capLat: Int64, key: Bool) {
        let t0 = nowMicros()
        lock.lock()
        let enc: Encoder = encoder
        lock.unlock()
        enc.encode(pb, pts: pts, forceKey: key) { [weak self] data, isKey, dropped in
            guard let self else { return }
            let encLat = nowMicros() - t0
            self.lock.lock()
            self.inflight -= 1
            // The encoder was swapped for another codec while this frame was in it: do not send it.
            if enc !== self.encoder { self.lock.unlock(); return }
            let c = self.client
            // Frame numbers count frames actually sent, so a frame the encoder skipped leaves no gap.
            var fid: UInt32 = 0
            if let data {
                self.frameId &+= 1
                fid = self.frameId
                // A frame far above both the recent average and its share of the rate: the screen
                // changed all at once. A link with room to spare sends that in a frame or two anyway.
                let bytes = Double(data.count), t = nowMicros()
                let share = Double(self.targetBps) / 8 / Double(max(self.targetFps, 1))
                let wholeScreen = Double(self.capture.width * self.capture.height) * 0.1 / 8
                if t > self.boostUntil + 1_000_000, self.frameBytesAvg > 0, bytes > self.frameBytesAvg * 4, bytes > share * 1.5,
                   Double(self.targetBps) / 8 * 0.066 < wholeScreen {
                    self.boostUntil = t + 1_200_000
                    logLine("big screen change (\(data.count / 1000) KB frame): fewer, sharper frames for a moment")
                    self.encoder.setFps(min(self.targetFps, Host.boostFps))
                    // Afterwards continue at the half rate if the link cannot keep full-rate frames sharp;
                    // adapt() goes back up once the picture settles.
                    if share * 8 < Double(self.capture.width * self.capture.height) * 0.03 { self.fullRateSharp = false }
                }
                self.frameBytesAvg = self.frameBytesAvg == 0 ? bytes : self.frameBytesAvg * 0.9 + bytes * 0.1
            } else if !dropped || key {
                self.needKey = true      // a real failure, or the skipped frame was the keyframe asked for
            }
            self.lock.unlock()
            guard let data else {
                if dropped { self.stats.droppedFrame() } else { self.stats.encodeFailed() }
                return
            }
            self.stats.encodedFrame(latencyUs: encLat, bytes: data.count, key: isKey)
            if let c { self.sendFrame(data, isKey: isKey, fid: fid, ptsUs: ptsUs, capLat: capLat, encLat: encLat, to: c) }
        }
    }

    func sendFrame(_ data: Data, isKey: Bool, fid: UInt32, ptsUs: UInt64, capLat: Int64, encLat: UInt64, to c: sockaddr_in) {
        let total = (data.count + maxFragmentPayload - 1) / maxFragmentPayload
        let base = data.startIndex
        for i in 0..<total {
            var w = W()
            w.u8(Pkt.video)
            w.u32(fid)
            w.u16(UInt16(i))
            w.u16(UInt16(total))
            w.u8(isKey ? 1 : 0)
            w.u64(ptsUs)
            w.u32(UInt32(bitPattern: Int32(clamping: capLat)))
            w.u32(UInt32(min(encLat, UInt64(UInt32.max))))
            let a = base + i * maxFragmentPayload
            w.d.append(data[a..<min(a + maxFragmentPayload, data.endIndex)])
            udp.send(sealer.seal(w.d), to: c)
            // Pace packets at four times the data rate: a big frame sent at full speed overflows
            // small buffers on a slow link, and the loss then asks for an even bigger keyframe.
            lock.lock()
            let rate = Double(max(targetBps * 4, 4_000_000))
            lock.unlock()
            paceOwedUs += Double(w.d.count + 40) * 8 / rate * 1e6
            if paceOwedUs > 2_000 { usleep(UInt32(paceOwedUs)); paceOwedUs = 0 }
        }
    }

    /// Runs every 50 ms: client timeout, keyframe on an idle screen, encoder failure recovery.
    func housekeeping() {
        guard running else { return }
        let now = nowMicros()
        lock.lock()
        if client != nil, now - lastHeard > 5_000_000 {
            logLine("controller timed out")
            client = nil
            lock.unlock()
            input.reset()
            lock.lock()
        }
        var resend: CVPixelBuffer?
        // The window server sends nothing while the screen is still, so a requested
        // keyframe has to be made from the last frame we saw.
        if client != nil, needKey, inflight == 0, now - lastAccepted > 100_000, now - lastKeyAt > 500_000, let pb = lastBuffer {
            resend = pb
            needKey = false
            lastKeyAt = now
            inflight += 1
            lastAccepted = now
        }
        lock.unlock()
        if let pb = resend {
            submit(pb, pts: CMClockGetTime(CMClockGetHostTimeClock()), ptsUs: now, capLat: 0, key: true)
        }
        if encoder.failures >= 5 {
            logLine("encoder: \(encoder.failures) failures in a row on \(encoder.backend.label), switching backend")
            if !encoder.openNext() { fail("No working video encoder is left."); return }
            lock.lock(); needKey = true; lock.unlock()
        }
    }

    // MARK: control path

    func handle(_ pkt: Data, _ from: sockaddr_in) {
        guard let plain = sealer.open(pkt), !plain.isEmpty else { stats.badPacket(); return }
        var r = R(plain)
        let type = r.u8()
        let now = nowMicros()
        if type == Pkt.hello {
            let ver = r.u16()
            let nonce = r.u64()
            guard r.ok, ver == protocolVersion else { return }
            // Optional: what the controller can decode in hardware (bit 1 = HEVC). Older builds send nothing.
            let caps = r.u8()
            let want: Codec = cfg.codec ?? ((r.ok && caps & 2 != 0) ? .hevc : .h264)
            // Optional: picture size chosen on the PC (1 = 1280 wide, 2 = 1600, 3 = 1920). Older builds send nothing.
            let q = Int(r.u8())
            let mode = r.ok && (1...3).contains(q) ? q : 0
            // Optional: the PC's screen size. On a Mac without a monitor, its screen takes that shape,
            // so the picture fills the PC's screen. Older builds send nothing.
            let pcW = Int(r.u16()), pcH = Int(r.u16())
            lock.lock()
            if reshaping { lock.unlock(); return }
            if r.ok, cfg.fitScreen, client == nil || nonce != clientNonce, VirtualScreen.allowed() {
                let target = VirtualScreen.target(pcWidth: pcW, pcHeight: pcH)
                let have = screen.size
                if target?.w != have?.w || target?.h != have?.h {
                    reshaping = true
                    lock.unlock()
                    logLine("screen: the PC's screen is \(pcW)x\(pcH)")
                    reshape(to: target)
                    return
                }
            }
            let isNew = client == nil || nonce != clientNonce
            if isNew {
                clientNonce = nonce
                token = UInt64.random(in: 1...UInt64.max)
                lastInputSeq = 0
                minRtt = .max
                rttWindowMin = .max
                rttWindowAt = now
                targetFps = cfg.fps
                if mode != 0 { setQuality(mode) } else { targetBps = Int(cfg.startMbps * 1e6) }
            }
            client = from
            lastHeard = now
            needKey = true
            let tok = token
            lock.unlock()
            if isNew {
                input.reset()
                logLine("controller connected from \(addrString(from))")
                // A smaller picture needs less data for each frame, so it stays sharp and quick on a slow link.
                let resized = mode != 0 && capture.resize(maxWidth: Host.sizes[mode - 1])
                if encoder.backend.codec != want || resized {
                    // HEVC is sharper at the same data rate on this Mac, but only some PCs decode it.
                    logLine("encoder: \(want.name) at \(capture.width)x\(capture.height) for this controller")
                    lock.lock()
                    let bps = targetBps
                    lock.unlock()
                    if let fresh = try? Encoder(width: capture.width, height: capture.height, preferred: want, fps: cfg.fps, bitrate: bps) {
                        lock.lock()
                        let old = encoder
                        encoder = fresh
                        needKey = true
                        lock.unlock()
                        old?.close()
                    }
                }
                if !InputInjector.trusted(prompt: false) {
                    logLine("WARNING: Accessibility permission is missing, mouse and keyboard will not work")
                }
            }
            var w = W()
            w.u8(Pkt.helloAck); w.u16(protocolVersion); w.u64(nonce); w.u64(tok)
            w.u16(UInt16(capture.width)); w.u16(UInt16(capture.height))
            w.u8(UInt8(cfg.fps)); w.u8(encoder.backend.codec.rawValue)
            udp.send(sealer.seal(w.d), to: from)
            return
        }
        let tok = r.u64()
        lock.lock()
        guard r.ok, client != nil, tok == token else { lock.unlock(); return }
        client = from
        lastHeard = now
        lock.unlock()

        switch type {
        case Pkt.ping:
            let cts = r.u64()
            var w = W()
            w.u8(Pkt.pong); w.u64(cts); w.u64(nowMicros())
            udp.send(sealer.seal(w.d), to: from)
            // Optional: the frame rate chosen on the PC (0 = no limit).
            let want = Int(r.u8())
            if r.ok {
                let cap = want == 0 ? cfg.fps : max(10, min(cfg.fps, want))
                lock.lock()
                if cap != userFps { userFps = cap; logLine("frame rate limit from the PC: \(cap) fps") }
                lock.unlock()
            }
            // Optional: picture size chosen on the PC (1, 2, 3; see Host.sizes).
            let mode = Int(r.u8())
            if r.ok, mode != quality, (1...3).contains(mode) {
                lock.lock()
                setQuality(mode)
                let t = targetBps
                lock.unlock()
                encoder.setBitrate(t)
            }
        case Pkt.feedback:
            _ = r.u32()                       // last complete frame id
            let got = r.u16(), lost = r.u16()
            let flags = r.u8()
            var rep = ClientReport()
            rep.queue = r.u8()
            rep.rttUs = r.u32(); rep.decodeUs = r.u32(); rep.renderUs = r.u32(); rep.e2eUs = r.u32(); rep.kbps = r.u32()
            let fps10 = r.u16()
            guard r.ok else { return }
            rep.fps = Double(fps10) / 10
            rep.lossPct = got + lost > 0 ? Double(lost) / Double(got + lost) * 100 : 0
            stats.clientReport(rep)
            adapt(rep, needKeyframe: flags & 1 != 0)
        case Pkt.input:
            let nx = r.u16(), ny = r.u16()
            let n = Int(r.u8())
            guard r.ok else { return }
            power.poke()        // wakes a sleeping screen
            if nx != 0xFFFF || ny != 0xFFFF { input.move(nx: nx, ny: ny) }
            for _ in 0..<n {
                let seq = r.u32(), kind = r.u8()
                let a = r.i32(), b = r.i32()
                guard r.ok else { return }
                // Events are repeated in later packets; apply each one once, in order.
                guard seq > lastInputSeq else { continue }
                lastInputSeq = seq
                switch kind {
                case 1: input.button(a, down: b != 0)
                case 2: input.key(vk: a, down: b != 0)
                case 3: input.scroll(dx: a, dy: b)
                case 4: input.type(scalar: UInt32(bitPattern: a))
                case 5: SystemCommand(rawValue: a)?.run(input: input, power: power)
                default: break
                }
            }
        case Pkt.bye:
            logLine("controller disconnected")
            lock.lock(); client = nil; lock.unlock()
            input.reset()
        default: break
        }
    }

    /// Picture widths the PC can choose: 1280 × 720, 1600 × 900, 1920 × 1080 (never above the screen's own).
    static let sizes = [1280, 1600, 1920]

    /// Data-rate range for a picture size. All start low and climb while the connection keeps
    /// up, so a slow link never begins with a backlog. Call with `lock` held.
    func setQuality(_ mode: Int) {
        quality = mode
        let ranges = [(250_000, 8_000_000, 1_000_000), (350_000, 15_000_000, 1_200_000), (500_000, 40_000_000, 1_500_000)]
        let (lo, hi, start) = ranges[mode - 1]
        (minBps, maxBps) = (lo, hi)
        targetBps = start
        logLine("picture size from the PC: \(Host.sizes[mode - 1]) wide, \(Double(targetBps) / 1e6) Mbps to start")
    }

    /// Congestion response: back off quickly on loss, rising delay or a growing decoder queue;
    /// recover slowly. Responsiveness comes first: bitrate drops before frame rate does.
    func adapt(_ r: ClientReport, needKeyframe: Bool) {
        let now = nowMicros()
        lock.lock()
        defer { lock.unlock() }
        if needKeyframe { needKey = true }
        if r.rttUs > 0 {
            minRtt = min(minRtt, r.rttUs)
            rttWindowMin = min(rttWindowMin, r.rttUs)
            if now - rttWindowAt > 20_000_000 {
                minRtt = rttWindowMin         // forget a fast route that is gone
                rttWindowMin = .max
                rttWindowAt = now
            }
        }
        // Delay above the connection's own: data is waiting in a queue somewhere on the way.
        let excess = minRtt != .max && r.rttUs > minRtt ? r.rttUs - minRtt : 0
        // One big frame briefly adds delay on a slow link; only a lasting rise means too much data.
        delayRun = excess > max(50_000, minRtt / 4) ? delayRun + 1 : 0
        let delayed = delayRun >= 2
        let backlog = excess > 200_000
        let congested = r.lossPct > 2 || delayed || r.queue > 3
        if congested {
            if now - lastDecrease > 300_000 {
                targetBps = max(minBps, Int(Double(targetBps) * (backlog || r.lossPct > 10 ? 0.5 : 0.8)))
                lastDecrease = now
            }
        } else if excess < 10_000, r.lossPct == 0, now - lastDecrease > 2_000_000, now - lastIncrease > 500_000,
                  Double(r.kbps) * 1000 > Double(targetBps) * 0.7 {
            // The picture uses the whole rate and the delay has not moved at all: room to spare, climb quickly.
            targetBps = min(maxBps, Int(Double(targetBps) * 1.25))
            lastIncrease = now
        } else if now - lastDecrease > 3_000_000, now - lastIncrease > 1_000_000,
                  Double(r.kbps) * 1000 > Double(targetBps) * 0.5 {
            // Only climb while the picture really uses the rate: a still screen proves nothing about
            // the connection, and a high unused target would flood it when the screen starts moving.
            targetBps = min(maxBps, Int(Double(targetBps) * 1.12))
            lastIncrease = now
        }
        // Each frame needs enough data to stay sharp (about 0.03 bits a pixel). When the link
        // cannot give that at the full frame rate and the picture really needs it (the encoder is
        // using most of the rate), send half as many frames, each twice as sharp. Go back up once
        // the rate allows, or the picture gets simpler (with margins, so it does not flip back and forth).
        let perFrame = Double(targetBps) / Double(cfg.fps)
        let needed = Double(capture.width * capture.height) * 0.03
        let used = Double(r.kbps) * 1000 / Double(max(targetBps, 1))
        if perFrame >= needed || (used < 0.4 && now > boostUntil + 500_000) { fullRateSharp = true }
        else if perFrame < needed * 0.75 && used > 0.7 { fullRateSharp = false }
        let half = max(15, cfg.fps / 2)
        let fps = !fullRateSharp || (targetBps <= minBps * 12 / 10 && (r.lossPct > 5 || backlog)) ? half : cfg.fps
        if fps != targetFps {
            logLine("frame rate: \(fps) a second (\(String(format: "%.1f", Double(targetBps) / 1e6)) Mbps for \(capture.width)x\(capture.height))")
            targetFps = fps
        }
        encoder.setBitrate(targetBps)
        encoder.setFps(now < boostUntil ? min(targetFps, Host.boostFps) : targetFps)
    }

    // MARK: diagnostics

    func report() {
        let s = stats.tick()
        lock.lock()
        let connected = client != nil
        let who = client.map { addrString($0) } ?? ""
        let tb = targetBps, tf = targetFps
        lock.unlock()
        power.keepAwake(connected)
        // Nobody connected for a minute: the Mac gets its usual screen back.
        let t = nowMicros()
        if connected { idleSince = 0 } else if idleSince == 0 { idleSince = t }
        lock.lock()
        let restore = !connected && !reshaping && screen.size != nil && t - idleSince > 60_000_000
        if restore { reshaping = true }
        lock.unlock()
        if restore { reshape(to: nil) }
        if connected && CGDisplayIsAsleep(capture.displayID) != 0 { power.poke() }
        onReport?(s, connected, who)
        if connected || cfg.bench > 0 {
            var line = String(format: "cap %.0ffps lat %.1f/%.1fms | enc %.0ffps %.1f/%.1fms %.1fMbps (target %.1f @%d) | drop %d skip %d fail %d key %d",
                              s.captureFps, s.capLatAvgMs, s.capLatP95Ms, s.sentFps, s.encAvgMs, s.encP95Ms, s.mbps,
                              Double(tb) / 1e6, tf, s.dropped, s.skipped, s.encodeFailures, s.keyframes)
            if connected {
                let c = s.client
                line += String(format: " | net rtt %.1fms loss %.1f%% | client %.0ffps dec %.1fms render %.1fms e2e %.1fms q%d",
                               Double(c.rttUs) / 1000, c.lossPct, c.fps, Double(c.decodeUs) / 1000,
                               Double(c.renderUs) / 1000, Double(c.e2eUs) / 1000, c.queue)
            }
            line += String(format: " | cpu %.0f%% gpu %@ mem %.0fMB | %@", s.cpuPct,
                           s.gpuPct.map { "\($0)%" } ?? "n/a", s.memMB, encoder.usingHardware ? "HW" : "SOFTWARE")
            logLine(line)
        }
        if cfg.bench > 0, nowMicros() - benchStart >= UInt64(cfg.bench) * 1_000_000 { finishBench() }
    }

    func finishBench() {
        let st = stats
        let secs = st.perSecondFps
        let mean = secs.isEmpty ? 0 : secs.reduce(0, +) / Double(secs.count)
        let sd = secs.isEmpty ? 0 : (secs.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(secs.count)).squareRoot()
        let result: [String: Any] = [
            "seconds": cfg.bench,
            "resolution": "\(capture.width)x\(capture.height)",
            "encoder": encoder.backend.label,
            "hardware": encoder.usingHardware,
            "frames_captured": st.totalCaptured,
            "frames_encoded": st.totalSent,
            "frames_dropped": st.totalDropped,
            "encode_failures": st.totalEncFail,
            "fps_mean": (mean * 10).rounded() / 10,
            "fps_stddev": (sd * 10).rounded() / 10,
            "capture_latency_ms": ["avg": Stats.avg(st.allCapLat), "p50": Stats.pct(st.allCapLat, 0.5),
                                   "p95": Stats.pct(st.allCapLat, 0.95), "p99": Stats.pct(st.allCapLat, 0.99)],
            "encode_latency_ms": ["avg": Stats.avg(st.allEncLat), "p50": Stats.pct(st.allEncLat, 0.5),
                                  "p95": Stats.pct(st.allEncLat, 0.95), "p99": Stats.pct(st.allEncLat, 0.99)],
            "avg_mbps": Double(st.totalBytes) * 8 / Double(max(1, cfg.bench)) / 1e6,
            "cpu_pct_avg": st.cpuSamples.isEmpty ? 0 : st.cpuSamples.reduce(0, +) / Double(st.cpuSamples.count),
            "gpu_pct_avg": st.gpuSamples.isEmpty ? -1 : Double(st.gpuSamples.reduce(0, +)) / Double(st.gpuSamples.count),
            "memory_mb": Stats.memoryMB(),
        ]
        if let d = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]),
           let txt = String(data: d, encoding: .utf8) {
            print("BENCH RESULT\n\(txt)")
            if !cfg.jsonOut.isEmpty { try? txt.write(toFile: cfg.jsonOut, atomically: true, encoding: .utf8) }
        }
        exit(0)
    }
}

// MARK: entry

private var keepAlive: Host?
private var keepLink: FileLink?

func runCLI(_ cfgIn: Config) -> Never {
    var cfg = cfgIn
    if cfg.pattern > 0 { runPattern(seconds: cfg.pattern) }
    if !cfg.probe.isEmpty {
        do { try Probe(target: cfg.probe, password: cfg.password, seconds: cfg.seconds).run() }
        catch { print("probe failed: \(error.localizedDescription)"); exit(1) }
        exit(0)
    }
    if cfg.password.isEmpty && cfg.bench == 0 {
        cfg.password = randomPassword()
        print("Password for this run: \(cfg.password)")
    }
    if !CGPreflightScreenCaptureAccess() {
        logLine("Screen Recording permission is missing. Asking macOS for it now.")
        logLine("Allow it in System Settings > Privacy & Security > Screen & System Audio Recording, then start rdhost again.")
        CGRequestScreenCaptureAccess()
        exit(77)
    }
    if cfg.bench == 0 && !InputInjector.trusted(prompt: true) {
        logLine("Accessibility permission is missing (needed for mouse and keyboard control).")
        logLine("Allow it in System Settings > Privacy & Security > Accessibility. Video still works without it.")
    }
    let host: Host
    do {
        host = try Host(cfg: cfg)
    } catch {
        logLine("start failed: \(error.localizedDescription)")
        exit(1)
    }
    keepAlive = host      // the threads only hold it weakly
    let link = FileLink(port: cfg.port, password: cfg.password)
    link.onNote = { logLine("files: \($0)") }
    // RD_CLIP_DIR: use two files in this folder in place of the Mac's clipboard (used by the loopback test).
    if let dir = ProcessInfo.processInfo.environment["RD_CLIP_DIR"] {
        let src = dir + "/mac_copy.txt", dst = dir + "/mac_clipboard.txt"
        link.clipRead = {
            let d = (try? FileManager.default.attributesOfItem(atPath: src)[.modificationDate]) as? Date
            return (Int((d?.timeIntervalSince1970 ?? 0) * 1000), try? String(contentsOfFile: src, encoding: .utf8))
        }
        link.clipWrite = { try? $0.write(toFile: dst, atomically: true, encoding: .utf8) }
        link.clipWriteItems = { urls, picture in
            let lines = urls.map { "\($0.path) \((try? Data(contentsOf: $0))?.count ?? -1)" }
            return (try? ((picture ? "picture\n" : "files\n") + lines.joined(separator: "\n")).write(toFile: dir + "/mac_items.txt", atomically: true, encoding: .utf8)) != nil
        }
    }
    link.onReady = { ready in
        // RD_TEST_SEND: a file to send as soon as the controller connects (used by the loopback test).
        if ready, let p = ProcessInfo.processInfo.environment["RD_TEST_SEND"] { link.send(URL(fileURLWithPath: p)) }
    }
    do { try link.start(); keepLink = link } catch { logLine("file transfer is off: \(error.localizedDescription)") }
    let c = cfg
    Task {
        do {
            try await host.start()
            if c.bench > 0 { logLine("benchmark: \(c.bench) s of capture + encode, no controller") }
            else { logLine("listening on UDP port \(c.port)") }
        } catch {
            logLine("start failed: \(error.localizedDescription)")
            exit(1)
        }
    }
    signal(SIGINT) { _ in exit(0) }
    dispatchMain()
}

func randomPassword() -> String {
    let chars = Array("abcdefghjkmnpqrstuvwxyz23456789")
    return String((0..<12).map { _ in chars.randomElement()! })
}

// Opened as an app (double-click) it shows the window; from a terminal it is the command-line host.
if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--make-icon" {
    makeIcon(path: CommandLine.arguments[2], size: Int(CommandLine.arguments[3]) ?? 512)
    exit(0)
} else if Bundle.main.bundlePath.hasSuffix(".app") && CommandLine.arguments.count <= 1 {
    runApp()
} else {
    runCLI(parseArgs())
}
