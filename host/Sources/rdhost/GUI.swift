import AppKit
import SwiftUI
import Combine
import ServiceManagement

// The host app window. Same look as AirMic: one status, one big button, three tiles.

final class HostModel: ObservableObject {
    enum Phase { case off, starting, waiting, live, blocked, failed }
    @Published var phase: Phase = .off
    @Published var fps = 0.0
    @Published var mbps = 0.0
    @Published var delayMs = 0.0
    @Published var controller = ""
    @Published var password: String
    @Published var ctrlIsCommand: Bool
    @Published var controlAllowed = InputInjector.trusted(prompt: false)
    @Published var addresses: [String] = HostModel.localAddresses()
    @Published var error = ""
    @Published var copied = false
    @Published var pulse = false
    @Published var hoverPower = false
    @Published var fileNote = ""
    @Published var filesReady = false
    var lastReceived: URL?
    @Published var tailscale = Tailscale.Status()
    private var files: FileLink?
    private var ticks = 0
    @Published var openAtLogin = SMAppService.mainApp.status == .enabled
    private var host: Host?
    private var retired: [Host] = []      // stopped hosts are kept, their threads may still be winding down
    private var timer: Timer?
    let port: UInt16 = 47800

    /// OVERSCALE_DEMO=waiting|live: the window with made-up values and nothing running, for
    /// screenshots that show no real address or password.
    static let demo = ProcessInfo.processInfo.environment["OVERSCALE_DEMO"]

    init() {
        if let demo = HostModel.demo {
            password = "k7m2xq9rwh4t"
            ctrlIsCommand = true
            addresses = ["100.64.0.10"]
            controlAllowed = true
            openAtLogin = true
            filesReady = demo == "live"
            tailscale = Tailscale.Status(text: demo == "live" ? "Tailscale · direct" : "Tailscale on · 100.64.0.10", state: 1)
            phase = demo == "live" ? .live : .waiting
            if demo == "live" { fps = 58; mbps = 3.2; delayMs = 42; controller = "100.64.0.22" }
            return
        }
        let d = UserDefaults.standard
        let saved = d.string(forKey: "password") ?? ""
        let pw = saved.isEmpty ? randomPassword() : saved
        password = pw
        ctrlIsCommand = d.object(forKey: "ctrlIsCommand") as? Bool ?? true
        if saved.isEmpty { d.set(pw, forKey: "password") }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.controlAllowed = InputInjector.trusted(prompt: false)
            self.addresses = HostModel.localAddresses()
            self.openAtLogin = SMAppService.mainApp.status == .enabled
            self.ticks += 1
            if self.ticks % 3 == 1 { self.refreshTailscale() }
            if self.phase == .blocked, CGPreflightScreenCaptureAccess() { self.phase = .off }
        }
    }

    static func localAddresses() -> [String] {
        var out: [String] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0 else { return out }
        defer { freeifaddrs(ifap) }
        var p = ifap
        while let i = p {
            defer { p = i.pointee.ifa_next }
            guard let sa = i.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  i.pointee.ifa_flags & UInt32(IFF_UP) != 0, i.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let s = String(cString: host)
                if !s.hasPrefix("169.254") { out.append(s) }
            }
        }
        // Home or office network first, Tailscale (100.x) after it.
        return out.sorted { !$0.hasPrefix("100.") && $1.hasPrefix("100.") }
    }

    var isOn: Bool { phase == .starting || phase == .waiting || phase == .live }

    func toggle() { isOn ? stop() : start() }

    func start() {
        error = ""
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            phase = .blocked
            return
        }
        var cfg = Config()
        cfg.port = port
        cfg.password = password
        cfg.ctrlIsCommand = ctrlIsCommand
        do {
            let h = try Host(cfg: cfg)
            h.onReport = { [weak self, weak h] snap, connected, who in
                DispatchQueue.main.async {
                    guard let self, let h, self.host === h, self.isOn else { return }
                    self.phase = connected ? .live : .waiting
                    self.controller = who.split(separator: ":").first.map(String.init) ?? ""
                    self.fps = connected ? snap.sentFps : 0
                    self.mbps = connected ? snap.mbps : 0
                    self.delayMs = connected ? Double(snap.client.e2eUs) / 1000 : 0
                }
            }
            h.onFatal = { [weak self, weak h] msg in
                DispatchQueue.main.async {
                    guard let self, let h, self.host === h else { return }
                    self.stop()
                    self.error = msg
                    self.phase = .failed
                }
            }
            host = h
            phase = .starting
            let link = FileLink(port: port, password: password)
            link.onNote = { [weak self, weak link] text in
                DispatchQueue.main.async { if let self, self.files === link { self.fileNote = text } }
            }
            link.onReceived = { [weak self] url in
                DispatchQueue.main.async { self?.lastReceived = url }
            }
            link.onReady = { [weak self, weak link] ready in
                DispatchQueue.main.async { if let self, self.files === link { self.filesReady = ready } }
            }
            do { try link.start(); files = link } catch { fileNote = "File transfer is off: \(error.localizedDescription)" }
            Task {
                do {
                    try await h.start()
                    await MainActor.run { if self.host === h, self.phase == .starting { self.phase = .waiting } }
                } catch {
                    await MainActor.run {
                        guard self.host === h else { return }
                        self.stop()
                        self.error = error.localizedDescription
                        self.phase = .failed
                    }
                }
            }
        } catch {
            self.error = error.localizedDescription
            phase = .failed
        }
    }

    func stop() {
        if let h = host {
            h.stop()
            retired.append(h)
        }
        host = nil
        files?.stop()
        files = nil
        filesReady = false
        fileNote = ""
        phase = .off
        fps = 0; mbps = 0; delayMs = 0; controller = ""
    }

    func newPassword() {
        password = randomPassword()
        UserDefaults.standard.set(password, forKey: "password")
        if isOn { stop(); start() }      // the old password stops working at once
    }

    /// Your own password instead of a random one. It stays until you change it.
    func choosePassword() {
        let alert = NSAlert()
        alert.messageText = "Set your own password"
        alert.informativeText = "At least 8 characters. Anyone with this password and this Mac's address can control the Mac, so make it hard to guess."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = password
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let new = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard new.count >= 8 else {
            error = "The password was not changed: it needs at least 8 characters."
            if phase == .off { phase = .failed }
            return
        }
        guard new != password else { return }
        password = new
        UserDefaults.standard.set(new, forKey: "password")
        if isOn { stop(); start() }      // the old password stops working at once
    }

    func copyPassword() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(password, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.copied = false }
    }

    func setCtrl(_ on: Bool) {
        ctrlIsCommand = on
        UserDefaults.standard.set(on, forKey: "ctrlIsCommand")
        host?.input.ctrlIsCommand = on
    }

    /// On: macOS opens this app when you log in, and sharing starts by itself.
    func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            self.error = "Could not change the login setting: \(error.localizedDescription)"
            if phase == .off { phase = .failed }
        }
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    func refreshTailscale() {
        let peer = phase == .live ? controller : ""
        DispatchQueue.global(qos: .utility).async {
            let st = Tailscale.check(peer: peer)
            DispatchQueue.main.async { self.tailscale = st }
        }
    }

    /// Sends files to the PC's Downloads folder.
    func sendFiles(_ urls: [URL]) {
        guard let f = files, filesReady else {
            fileNote = "Connect from the PC first, then send the file."
            return
        }
        urls.forEach { f.send($0) }
    }

    /// Shows the folder where files from the PC are saved, with the newest one selected when known.
    func openReceived() {
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
        if let last = lastReceived, FileManager.default.fileExists(atPath: last.path) {
            NSWorkspace.shared.activateFileViewerSelecting([last])
        } else {
            NSWorkspace.shared.open(dir)
        }
    }

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.title = "Send to the PC"
        panel.prompt = "Send"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK { sendFiles(panel.urls) }
    }

    func openSettings(_ pane: String) {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(u) }
    }
}

// MARK: theme (AirMic's palette)

struct Theme {
    let dark: Bool
    static func hsl(_ h: Double, _ s: Double, _ l: Double) -> Color {
        let v = l + s * min(l, 1 - l)
        let sv = v == 0 ? 0 : 2 * (1 - l / v)
        return Color(hue: h / 360, saturation: sv, brightness: v)
    }
    var background: Color { dark ? Theme.hsl(215, 0.15, 0.12) : Theme.hsl(215, 0.15, 0.92) }
    var foreground: Color { dark ? Theme.hsl(215, 0.15, 0.92) : Theme.hsl(215, 0.15, 0.25) }
    var muted: Color { dark ? Theme.hsl(215, 0.12, 0.68) : Theme.hsl(215, 0.15, 0.45) }
    var primary: Color { dark ? Theme.hsl(215, 0.50, 0.66) : Theme.hsl(215, 0.35, 0.55) }
    var onPrimary: Color { dark ? Theme.hsl(215, 0.35, 0.12) : Theme.hsl(215, 0.35, 0.96) }
    var bad: Color { dark ? Theme.hsl(0, 0.60, 0.68) : Theme.hsl(0, 0.40, 0.55) }
    let live = Color(red: 0x10 / 255, green: 0xb9 / 255, blue: 0x81 / 255)
    let wait = Color(red: 0xf5 / 255, green: 0x9e / 255, blue: 0x0b / 255)
    let on = Color(red: 0x05 / 255, green: 0x96 / 255, blue: 0x69 / 255)
}

struct LogoMark: View {
    let t: Theme
    var size: CGFloat = 28
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous).fill(t.primary)
            // a screen with a cursor: this Mac, seen from somewhere else
            RoundedRectangle(cornerRadius: size * 0.08).stroke(t.onPrimary, lineWidth: size * 0.065)
                .frame(width: size * 0.56, height: size * 0.38).offset(y: -size * 0.06)
            Capsule().fill(t.onPrimary).frame(width: size * 0.30, height: size * 0.065).offset(y: size * 0.25)
            Image(systemName: "cursorarrow").font(.system(size: size * 0.30, weight: .bold))
                .foregroundStyle(t.onPrimary).offset(x: size * 0.05, y: -size * 0.04)
        }
        .frame(width: size, height: size)
    }
}

struct HostView: View {
    @ObservedObject var m: HostModel
    @Environment(\.colorScheme) var scheme

    var t: Theme { Theme(dark: scheme == .dark) }
    var tone: Color {
        switch m.phase {
        case .off: return t.muted
        case .starting, .waiting: return t.wait
        case .live: return t.live
        case .blocked, .failed: return t.bad
        }
    }
    var stateWord: String {
        switch m.phase {
        case .off: return "Off"
        case .starting: return "Starting"
        case .waiting: return "Waiting"
        case .live: return "Connected"
        case .blocked: return "Needs permission"
        case .failed: return "Problem"
        }
    }
    var headline: String {
        switch m.phase {
        case .off: return "Sharing is off"
        case .starting: return "Starting…"
        case .waiting: return "Waiting for your PC"
        case .live: return "Your PC is controlling this Mac"
        case .blocked: return "Screen Recording is not allowed"
        case .failed: return "Sharing could not start"
        }
    }
    var subline: String {
        let addr = m.addresses.isEmpty ? "no network" : m.addresses.joined(separator: "  or  ")
        switch m.phase {
        case .off: return "Press Start, then open Overscale on your Windows PC."
        case .starting: return "Getting the screen ready."
        case .waiting: return "On the PC, enter this address and the password below.\n\(addr)"
        case .live:
            let d = m.delayMs > 0 ? String(format: " · %.0f ms delay", m.delayMs) : ""
            return String(format: "%@ · %.0f frames a second · %.1f Mbps%@", m.controller, m.fps, m.mbps, d)
        case .blocked: return "Allow Overscale Host under Screen & System Audio Recording, then quit and open it again."
        case .failed: return m.error
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Title bar
            HStack(spacing: 10) {
                Spacer().frame(width: 62)          // room for the macOS window buttons
                LogoMark(t: t)
                Text("Overscale").font(.system(size: 16, weight: .heavy))
                Text("Host 1.4").font(.system(size: 11, weight: .medium)).foregroundStyle(t.muted).padding(.top, 2)
                Spacer()
                let tsColor = m.tailscale.state == 1 ? t.on : (m.tailscale.state == 2 ? t.wait : t.muted)
                HStack(spacing: 7) {
                    Circle().fill(tsColor).frame(width: 7, height: 7).opacity(m.tailscale.state == 0 ? 0.6 : 1)
                    Text(m.tailscale.text).font(.system(size: 11, weight: .bold))
                }
                .foregroundStyle(tsColor).padding(.horizontal, 11).frame(height: 26)
                .background(Capsule().fill(tsColor.opacity(0.13)))
                .help("Tailscale lets your PC reach this Mac from anywhere.")
            }
            .frame(height: 56).padding(.horizontal, 14)

            // Status and the one main button
            VStack(spacing: 20) {
                HStack(spacing: 8) {
                    Circle().fill(tone).frame(width: 8, height: 8)
                        .opacity(m.pulse && (m.phase == .waiting || m.phase == .live || m.phase == .starting) ? 0.35 : 1)
                    Text(stateWord.uppercased()).font(.system(size: 11, weight: .bold)).tracking(0.9)
                }
                .foregroundStyle(tone)
                .padding(.horizontal, 12).frame(height: 28)
                .background(Capsule().fill(tone.opacity(0.13)))

                VStack(spacing: 6) {
                    Text(headline).font(.system(size: 28, weight: .heavy)).multilineTextAlignment(.center)
                    Text(subline).font(.system(size: 14)).foregroundStyle(t.muted)
                        .multilineTextAlignment(.center).frame(maxWidth: 480).textSelection(.enabled)
                }

                if m.phase == .blocked {
                    Button { m.openSettings("Privacy_ScreenCapture") } label: {
                        Label("Open settings", systemImage: "wrench.fill").font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white).padding(.horizontal, 20).frame(height: 40)
                            .background(Capsule().fill(t.bad))
                    }.buttonStyle(.plain)
                }

                Button { m.toggle() } label: {
                    ZStack {
                        if m.isOn {
                            Circle().fill(tone.opacity(0.14))
                            Circle().stroke(tone, lineWidth: 3)
                        } else {
                            Circle().fill(t.primary)
                        }
                        if m.phase == .starting {
                            ProgressView().controlSize(.large)
                        } else {
                            Image(systemName: "power").font(.system(size: 38, weight: .semibold))
                                .foregroundStyle(m.isOn ? tone : t.onPrimary)
                        }
                    }
                    .frame(width: 112, height: 112)
                    .shadow(color: (m.isOn ? tone : t.primary).opacity(0.45), radius: m.isOn ? 18 : 14, y: m.isOn ? 0 : 8)
                    .scaleEffect(m.hoverPower ? 1.04 : 1)
                    .animation(.easeOut(duration: 0.15), value: m.hoverPower)
                }
                .buttonStyle(.plain)
                .onHover { m.hoverPower = $0 }
                .accessibilityLabel(m.isOn ? "Stop sharing" : "Start sharing")

                Text(m.isOn ? "STOP" : "START").font(.system(size: 12, weight: .bold)).tracking(1.6)
                    .foregroundStyle(t.muted).padding(.top, -10)

                // Frame-rate meter: full = 60 frames a second
                HStack(alignment: .bottom, spacing: 3) {
                    let lit = m.phase == .live ? Int((min(m.fps, 60) / 60 * 32).rounded()) : 0
                    ForEach(0..<32, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(i < lit ? t.live : t.muted.opacity(0.22))
                            .frame(width: 6, height: i < lit ? 24 : 7)
                    }
                }
                .frame(height: 24).opacity(m.phase == .live ? 1 : 0.35)
                .animation(.linear(duration: 0.2), value: m.fps)
                .accessibilityLabel("Frame rate")

            }
            .padding(.horizontal, 32).frame(maxHeight: .infinity)

            // Files: always shown, so it is clear where file transfer is and when it can be used.
            tile("Files") {
                HStack(spacing: 10) {
                    Button { m.chooseFiles() } label: {
                        Label("Send a file to the PC", systemImage: "arrow.up.doc").font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(m.filesReady ? .white : t.muted).padding(.horizontal, 16).frame(height: 44)
                            .background(Capsule().fill(m.filesReady ? t.primary : t.muted.opacity(0.12)))
                    }
                    .buttonStyle(.plain).disabled(!m.filesReady)
                    .help("It goes to the PC's Downloads folder. You can also drop files on this window.")
                    Button { m.openReceived() } label: {
                        Label("Received files", systemImage: "folder").font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(t.muted).padding(.horizontal, 16).frame(height: 44)
                            .background(Capsule().fill(t.muted.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .help("Files sent from the PC are saved in this Mac's Downloads folder.")
                    Text(m.fileNote.isEmpty
                         ? (m.filesReady ? "Ready. Choose a file, or drop files on this window."
                                         : "Works while the PC is connected. Files from the PC land in Downloads.")
                         : m.fileNote)
                        .font(.system(size: 12)).foregroundStyle(t.muted).lineLimit(2).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 12)

            // Tiles
            HStack(spacing: 12) {
                tile("Password") {
                    HStack(spacing: 6) {
                        Text(m.password).font(.system(size: 15, weight: .semibold, design: .monospaced))
                            .foregroundStyle(t.foreground).textSelection(.enabled).frame(maxWidth: .infinity)
                        iconButton(m.copied ? "checkmark" : "doc.on.doc", m.copied ? "Copied" : "Copy the password") { m.copyPassword() }
                        iconButton("pencil", "Set your own password") { m.choosePassword() }
                        iconButton("arrow.clockwise", "Make a new random password") { m.newPassword() }
                    }
                    .padding(.horizontal, 6).frame(height: 44)
                    .background(Capsule().fill(t.muted.opacity(0.12)))
                }
                .frame(maxWidth: .infinity).layoutPriority(1.5)

                tile("Windows keys") {
                    toggle(icon: "command", text: m.ctrlIsCommand ? "Mapped" : "As typed", on: m.ctrlIsCommand, bad: false) {
                        m.setCtrl(!m.ctrlIsCommand)
                    }
                    .help("On: Windows shortcuts do the Mac thing. Ctrl+C/V/Z/S copy, paste, undo, save. Alt+Tab switches apps, Alt+F4 quits. Ctrl+arrows jump by word, Home and End go to the line's start and end. F5 reloads, Print Screen takes a picture, the Windows key opens Spotlight.")
                }
                .frame(width: 150)

                tile("Open at login") {
                    toggle(icon: "power", text: m.openAtLogin ? "On" : "Off", on: m.openAtLogin, bad: false) {
                        m.setOpenAtLogin(!m.openAtLogin)
                    }
                    .help("On: this app opens when you log in to the Mac, and sharing starts by itself.")
                }
                .frame(width: 150)

                tile("PC control") {
                    toggle(icon: m.controlAllowed ? "cursorarrow.click.2" : "exclamationmark.triangle",
                           text: m.controlAllowed ? "Allowed" : "Allow…", on: false, bad: !m.controlAllowed) {
                        if !m.controlAllowed {
                            _ = InputInjector.trusted(prompt: true)
                            m.openSettings("Privacy_Accessibility")
                        }
                    }
                    .help(m.controlAllowed ? "The PC can move the pointer and type." : "Without this the PC can only watch. Allow Overscale Host under Accessibility.")
                }
                .frame(width: 170)
            }
            .padding([.horizontal, .bottom], 16)
        }
        .foregroundStyle(t.foreground)
        .background(t.background)
        .ignoresSafeArea()
        .onDrop(of: ["public.file-url"], isTargeted: nil) { providers in
            for p in providers {
                p.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                    guard let d = item as? Data, let u = URL(dataRepresentation: d, relativeTo: nil) else { return }
                    DispatchQueue.main.async { m.sendFiles([u]) }
                }
            }
            return true
        }
        .onAppear { withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { m.pulse = true } }
    }

    func tile<V: View>(_ label: String, @ViewBuilder content: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label.uppercased()).font(.system(size: 11, weight: .bold)).tracking(0.7).foregroundStyle(t.muted)
            content()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(t.muted.opacity(0.08)))
    }

    func toggle(icon: String, text: String, on: Bool, bad: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 13, weight: .semibold))
                Text(text).font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(on ? .white : (bad ? t.bad : t.muted))
            .frame(maxWidth: .infinity).frame(height: 44)
            .background(Capsule().fill(on ? t.on : (bad ? t.bad.opacity(0.18) : t.muted.opacity(0.12))))
        }
        .buttonStyle(.plain)
    }

    func iconButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(t.muted)
                .frame(width: 32, height: 32).contentShape(Circle())
        }
        .buttonStyle(.plain).help(label).accessibilityLabel(label)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = HostModel()
    var window: NSWindow!

    func applicationDidFinishLaunching(_ n: Notification) {
        if HostModel.demo == nil { logLine("system: restart and power off from the PC: macOS answer \(SystemCommand.automationStatus()) (0 allowed, -1744 will ask once, -1743 refused)") }
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 640),
                          styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.title = "Overscale Host"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: HostView(m: model))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if model.openAtLogin, HostModel.demo == nil { model.start() }      // set up to run by itself: start sharing right away

        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Hide Overscale Host", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit Overscale Host", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        menu.addItem(appItem)
        NSApp.mainMenu = menu
    }

    // Closing the window keeps sharing going; Quit (Cmd-Q) stops it. Clicking the Dock icon brings the window back.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }
    func applicationWillTerminate(_ n: Notification) { model.stop() }
}

func runApp() -> Never {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
    exit(0)
}
