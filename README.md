# Overscale

Control a Mac from a Windows PC. The Mac's screen, mouse and keyboard appear in a window on the PC, over your own network or [Tailscale](https://tailscale.com).

[![Latest release](https://img.shields.io/github/v/release/hasanswork/overscale)](https://github.com/hasanswork/overscale/releases/latest)
![Host: macOS](https://img.shields.io/badge/host-macOS-lightgrey)
![Controller: Windows](https://img.shields.io/badge/controller-Windows%2010%2F11-blue)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)

| On the Mac | On the PC |
|---|---|
| ![Overscale Host on the Mac, a PC connected](docs/screenshots/mac-connected.png) | ![Overscale on Windows, connected to the Mac](docs/screenshots/windows-connected.png) |
| ![Overscale Host waiting for a PC](docs/screenshots/mac-waiting.png) | ![Overscale on Windows before connecting](docs/screenshots/windows-start.png) |

The addresses and password in the pictures are made up.

## Download

Get both files from the [latest release](https://github.com/hasanswork/overscale/releases/latest):

- **Mac (the computer you control):** `Overscale_Host.dmg`
- **Windows (the computer you sit at):** `Overscale_Setup.exe`

Neither is signed with a paid certificate. On Windows, SmartScreen warns on first run: choose "More info", then "Run anyway". On the Mac, right-click the app and choose Open the first time.

## Quick start

1. **Mac:** open `Overscale_Host.dmg`, drag the app to Applications and open it. Allow Screen Recording (to show the screen) and Accessibility (to take mouse and keyboard) when macOS asks.
2. **Mac:** press the big button. The window shows the Mac's address and a password.
3. **Windows:** run `Overscale_Setup.exe`, type the address and the password, and press Connect. The Mac's screen opens in its own window.
4. Next time, click the saved Mac in the launcher: one click connects.

Both computers must be able to reach each other: on the same network, or both signed in to the same Tailscale account. There is no relay server.

## What it does

- **Hardware video both ways:** the Mac encodes with its video chip (HEVC, or H.264 when the PC cannot decode HEVC in hardware), the PC decodes and draws on its graphics card.
- **Follows the connection:** the data rate and frame rate (30 or 60) adjust by themselves, so a slow link stays responsive instead of falling behind.
- **Windows keys work on the Mac:** Ctrl+C/V/Z, Alt+Tab, Alt+F4, Home/End and more do the Mac equivalent. While the Mac's window is in front, every key goes to the Mac.
- **Clipboard:** text both ways; files and pictures copied on the PC paste on the Mac.
- **File transfer** both ways, encrypted like the picture.
- **Encrypted:** every packet is sealed with ChaCha20-Poly1305, with keys made from the password.
- **Runs by itself:** both apps can start at login; the Windows app stays in the tray.
- **Fills your screen:** a Mac without a monitor takes the shape of the PC's screen, so full screen has no black bars.
- **Mac power and login from the PC:** Lock, Restart, Power off, and one-click Unlock with a saved Mac login password.
- **Saved Macs show their status:** ready, on but not started, or offline.
- **F11** for full screen, **Ctrl+Alt+Shift+D** for a diagnostics panel.

## Requirements

- **Mac:** macOS 14 or later. Built and tested on Apple silicon.
- **PC:** Windows 10 or 11, 64-bit, with the WebView2 runtime (part of Windows 11; Windows 10 gets it with Microsoft Edge).

## The apps in detail

- **Mac, `Overscale Host.app`:** one Start/Stop button, a fixed password (changes only with the refresh button), Ctrl-as-Command switch, open-at-login switch (sharing then starts by itself), Tailscale status, send a file to the PC. Closing the window keeps sharing; Quit stops it.
- **Windows, `Overscale_Setup.exe`:** installs for the current user (Start menu, optional desktop shortcut, optional start with Windows, listed under Installed apps for removal). The app has a launcher (address, password, Connect), the Mac's screen in its own window, full screen (button or F11), send a file (button or drop on the Mac's screen), Tailscale status, remembered password (Windows DPAPI). Closing the launcher keeps it in the tray.
- **Saved Macs:** after a connection works, the Mac's address and password are saved (password encrypted with Windows DPAPI) and shown as a chip in the launcher: one click connects. The × on a chip forgets it.
- **Codec:** chosen per PC when it connects. HEVC when the PC's GPU and Windows both have a hardware HEVC decoder (on this Mac's encoder it measured about 1.5 dB sharper than H.264 at 3 Mbps, same 6 ms encode time), otherwise H.264. `--codec h264|hevc` forces one.
- **Clipboard:** text copied on one computer can be pasted on the other, both ways, while connected. Files and pictures copied on the PC can be pasted on the Mac: they are sent when the Mac's screen window comes to the front (up to 300 MB; folders are left out), and the window title shows the progress. Text copied on the PC before connecting is shared the same way. Items a password manager marks as secret are never sent from the Mac. Can be switched off on the Mac.
- **Windows keys:** with the Mac's "Windows keys" switch on, Windows shortcuts do the Mac thing: Ctrl+C/V/Z/S, Ctrl+Y redo, Alt+Tab, Alt+F4, Ctrl+arrows and Ctrl+Backspace by word, Home/End, Ctrl+Home/End, F5, Print Screen (picture on the Mac), and the Windows key alone opens Spotlight.
- **Picture size:** chosen on the PC: 1280 × 720, 1600 × 900 or 1920 × 1080 (never above the Mac's own screen). A smaller picture gets more data per pixel, so it stays clear on a slow link; the PC stretches it smoothly to fit the window. The data rate starts low, climbs while the connection keeps up, backs off within a third of a second when delay rises, and packets are paced so a big frame does not overflow a slow link. On a simulated 1.4 Mbps link with 85 ms each way, delay went from about 1.2 s (1.1.0) to 50–90 ms.
- **Frame rate:** 60 means up to 60. When the data rate cannot give each frame about 0.03 bits a pixel at 60, the Mac sends 30 sharper frames instead, and returns to 60 when the rate allows.
- **Keys on the PC:** while the Mac's screen window is in front, every key goes to the Mac and Windows reacts to none of them (Alt+Tab, the Windows key, Alt+F4…). F11 is kept to enter and leave full screen. Ctrl+Alt+Del and Win+L cannot be taken by any program.
- **Password:** random by default, or your own (pencil button, at least 8 characters). Either stays until you change it.
- **Pointer:** the video carries no pointer. The Mac sends its pointer picture and the PC draws it at the local mouse position, never smaller than a normal pointer on the PC's display.
- **File transfer:** a TCP connection on the same port as the video, so it follows the same route (Tailscale when the video uses it). Keys come from the password plus fresh random numbers per connection. Files land in the other side's Downloads folder. Single files only; zip a folder first.
- **Tailscale status:** read from the local `tailscale status --json`: off, on, and for the connected peer "direct" or "relayed".

## Tested, and not tested

- In daily use between one Mac mini and one Windows laptop over Tailscale: picture, mouse, keyboard, text clipboard, file transfer, full screen, tray, auto-start.
- The Mac side has automated loopback tests against the Windows protocol code built natively (video, file transfer, clipboard, simulated slow links).
- Not tested yet: copying files and pictures from the real Windows clipboard, seeing and unlocking the Mac's lock screen from the PC, AMD graphics cards, more than one Mac display.
- The Mac app is signed with a local self-signed certificate; the Windows .exe is unsigned.
- Protocol version 2: builds older than this do not connect.

## Layout

- `host/` — macOS host, Swift package (`rdhost`). Builds with the Command Line Tools, no Xcode needed.
- `client/` — Windows controller, Rust (`rdclient.exe`). Cross-compiled on this Mac with `cargo xwin`.
- `docs/` — screenshots and [decisions](docs/DECISIONS.md). [CHANGELOG.md](CHANGELOG.md) lists the releases.
- `dist/` (not in git) — built apps: `Overscale Host.app`, `Overscale_Host.dmg`, `Overscale_Setup.exe`, `rdhost` (command-line host and test tools).
- Mac app and .dmg: `host/build_app.sh`. Windows setup .exe: `client/build_release.sh`. Windows launcher page: `client/src/launcher.html`.

## Host pipeline

| Stage | Technology | Notes |
|---|---|---|
| Capture | ScreenCaptureKit | NV12 IOSurface buffers; the window server sends a frame only when the screen changed |
| Encode | VideoToolbox, hardware, low-latency rate control | Takes the capture buffer directly, no CPU copy of pixels. H.264 (default) or HEVC |
| Transport | UDP, ChaCha20-Poly1305 on every packet | 1200-byte fragments, keyframes only on demand |
| Input | CGEvent | Mouse, wheel, keyboard; Windows Ctrl maps to Command |
| Adaptation | Bitrate first, then frame rate | Driven by loss, delay growth and decoder queue reported by the controller |

Encoder fallback order, each step logged: HEVC hardware low-latency → H.264 hardware low-latency → H.264 hardware → H.264 software (with a warning). Five encode failures in a row switch to the next one.

## Controller pipeline (Windows)

| Stage | Technology | Notes |
|---|---|---|
| Transport | UDP, same encryption | No jitter buffer: a frame is decoded the moment its last packet arrives |
| Decode | Media Foundation decoder on a Direct3D 11 device (DXVA) | Low-latency mode. Works with NVIDIA, Intel and AMD through their normal drivers |
| Display | Direct3D 11 video processor into a flip swap chain | The decoded NV12 texture never leaves the GPU. Presents at once, tearing allowed where supported |
| Input | Win32 messages + low-level keyboard hook | Mouse at up to 250 Hz; Win, Alt+Tab, Alt+Esc, Ctrl+Esc go to the Mac while the window is in front |
| Diagnostics | Panel over the video, `rdclient.log` next to the .exe | Ctrl+Alt+Shift+D shows or hides the panel |

GPU layer: at start it logs every adapter (vendor, model, memory), the driver version and which hardware decode profiles exist (H.264, HEVC, HEVC 10-bit, AV1). If hardware decode fails three frames in a row the decoder is rebuilt; after two failed rebuilds it switches to software decode and says so in the panel and the log. It never installs or changes drivers.

Stale frames: if frames queue up behind the decoder, the older ones are decoded (later frames need them) but not shown.

Run it: double-click `rdclient.exe` and enter the Mac's address and the password, or `rdclient.exe <mac-ip> <password>`.

Build it:

```bash
cd client && cargo xwin build --release --target x86_64-pc-windows-msvc
```

## Build and run the host

```bash
cd host && swift build -c release
```

```bash
./.build/release/rdhost --password <shared password>
```

Options: `--port` (default 47800), `--fps`, `--mbps`, `--min-mbps`, `--max-mbps`, `--codec h264|hevc`, `--max-width`, `--keep-ctrl`.

macOS permissions: Screen Recording (video) and Accessibility (mouse and keyboard).

Test tools built into the same binary:

- `rdhost --bench 10` — capture + encode with no controller, prints a JSON summary.
- `rdhost --probe 127.0.0.1:47800 --password X --seconds 10` — a test controller: connects, hardware-decodes, sends feedback, prints measured latencies.
- `rdhost --pattern 12` — a window with constant motion, so tests have 60 changing frames a second.

## Measured on this Mac (M6, 1920×1080 @ 60 Hz, 2026-12-18)

Host + test pattern + test controller on the same machine (loopback), 10 s each.

| Measure | H.264 | HEVC |
|---|---|---|
| Frames received / lost / decode errors | 598 / 0 / 0 | 598 / 0 / 0 |
| Frame rate (mean, std dev) | 60.0, 0.3 | 60.0, 0.3 |
| Encode latency, avg / p99 | 6.6 / 7.1 ms | 6.7 / 7.1 ms |
| Network (loopback), avg | 0.6 ms | 0.5 ms |
| Hardware decode (Mac), avg / p99 | 1.3 / 1.5 ms | 1.2 / 1.4 ms |
| Host CPU | about 10 % of one core | about 10 % |
| Host memory | 17 MB | 16 MB |
| Bitrate used for this content | 3.0 Mbps | 2.5 Mbps |

ScreenCaptureKit hands a frame over about 11 ms **before** the display time it is stamped with. Encode + loopback + decode take about 8.5 ms, so the decoded frame is ready before the host's own screen shows it.

Interop check: the controller's Rust protocol code, built natively on the Mac, connected to the host over loopback and received 356 frames in 6 s; the host decoded its feedback and input packets correctly.

Not measured yet: a real network, Windows decode and render, input-to-display latency, glass-to-glass latency, and the comparison with RustDesk. These need the controller running on a Windows PC. Software can time up to the Present call; true glass-to-glass needs a camera filming both screens.

## Wire protocol v2

Every datagram: `nonce(12) | ciphertext | tag(16)`. Keys: HKDF-SHA256 of the password, salt `rdesk-v1`, info `h2c` (host to controller) or `c2h`. Nonce: 4 random bytes chosen at start-up + 64-bit little-endian packet counter. Integers are little-endian.

| Type | Direction | Fields after the type byte |
|---|---|---|
| 1 hello | C→H | version u16, client nonce u64, then optional: capabilities u8 (bit 0 H.264, bit 1 HEVC hardware decode), picture size u8 (1, 2 or 3), PC screen width u16, height u16 |
| 2 helloAck | H→C | version u16, client nonce u64, token u64, width u16, height u16, fps u8, codec u8 (0 H.264, 1 HEVC) |
| 3 video | H→C | frame id u32, fragment u16, fragment count u16, flags u8 (1 = keyframe), display time µs u64, handover offset µs i32, encode µs u32, Annex-B bytes |
| 4 input | C→H | token u64, x u16, y u16 (0–65535 of the screen, 0xFFFF both = no move), count u8, then per event: seq u32, kind u8 (1 button, 2 key, 3 wheel, 4 type the character with code a, 5 system command: a = 1 lock, 2 restart, 3 power off, 4 wake the screen), a i32, b i32 |
| 5 ping | C→H | token u64, controller time µs u64, then optional: frame-rate limit u8, picture size u8 |
| 6 pong | H→C | controller time u64, host time u64 |
| 7 feedback | C→H | token u64, last frame u32, received u16, lost u16, flags u8 (1 = need keyframe), decoder queue u8, rtt µs u32, decode µs u32, render µs u32, end-to-end µs u32, kbps u32, fps×10 u16 |
| 8 bye | C→H | token u64 |
| TCP, same port | both | file transfer: 16 random bytes each way, then frames `u32 length, ciphertext, tag`; first byte 1 begin (u64 size, name), 2 data, 3 end, 4 abort, 5 hello, 6 clipboard text (UTF-8), 7 copied files or picture follow (u8: 1 files, 2 picture), 8 end of those |
| 9 cursor | H→C | picture id u32, fragment u16, fragment count u16, bitmap w u16, h u16, hot spot x u16, y u16, on-screen w u16, h u16 (video pixels), RGBA bytes |

Button and key events are repeated in later input packets; the host applies each sequence number once.

## Known limits

- One controller at a time, main display only, IPv4, direct connection only (no relay or NAT traversal yet).
- The password is the only secret. Use a long random one; the host prints one if none is given.
- No audio. Pictures and files copied on the Mac cannot be pasted on the PC yet (text can).

## More

- [CHANGELOG.md](CHANGELOG.md): what changed in each release.
- [docs/CHECKLIST.md](docs/CHECKLIST.md): every change from the first build, as a checklist.
- [docs/DECISIONS.md](docs/DECISIONS.md): why things are the way they are, measurements, what was tried and dropped, open items, and where the logs are.

## License

[MIT](LICENSE).
