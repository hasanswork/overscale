# Overscale: every change, from the start

2026-12-19

Mac host (Swift) and Windows controller (Rust). A ticked box means built and delivered. Notes in *italics* say what is still untested.

## 1. First build (as "RemoteDesk")

- [x] Mac host: screen capture with ScreenCaptureKit, hardware video encoding with VideoToolbox
- [x] Windows controller: hardware decoding with Media Foundation, drawing with Direct3D 11
- [x] Encrypted UDP link (ChaCha20-Poly1305, keys from the password)
- [x] Mouse and keyboard from the PC injected on the Mac
- [x] Automatic data rate and frame rate, following loss and delay
- [x] Diagnostics panel on Windows (Ctrl+Alt+Shift+D) and a log file
- [x] Built-in test tools on the Mac: benchmark, test controller, moving test pattern
- [x] Rust and the Windows cross-compile tools installed on the Mac
- [x] First Windows build confirmed working against the Mac over Tailscale

## 2. Look and everyday use

- [x] Both apps in the AirMic style: one status, one big button, tiles
- [x] Smooth pointer: the PC draws the pointer itself, so it moves with no network delay
- [x] Bigger Mac pointer on the Windows viewer
- [x] Fixed password on the Mac; password remembered on Windows
- [x] Local signing certificate on the Mac, so permissions survive rebuilds
- [x] Windows installer (Start menu, optional desktop shortcut, listed under Installed apps)
- [x] Mac app packaged as a .dmg
- [x] Start at login on both machines
- [x] Full-screen button on Windows
- [x] File transfer both ways over Tailscale
- [x] Renamed to **Overscale**
- [x] Tailscale status shown in both apps (off, on, direct, relayed)
- [x] Windows app keeps running in the tray when its window is closed
- [x] Pushed to GitHub

## 3. Control accuracy and settings

- [x] Fixed missed clicks (pointer position matched exactly to the Mac's screen)
- [x] Frame-rate target: 30 or 60
- [x] Your own permanent password on the Mac
- [x] Saved Macs on Windows with one-click connect
- [x] Picture-quality choice on Windows

## 4. Releases 1.0.0 to 1.1.0

- [x] Repository made public; release **1.0.0**
- [x] Codec chosen automatically: HEVC when the PC decodes it in hardware, otherwise H.264 (release **1.0.1**)
- [x] Always-visible Files tile on the Mac (release **1.0.2**)
- [x] Text clipboard both ways
- [x] Clearer picture indicator on Windows, showing the codec
- [x] Windows shortcuts mapped to Mac ones: Ctrl+C/V/Z, Ctrl+Y, Alt+Tab, Alt+F4, Ctrl+arrows, Home/End, Print Screen and more (release **1.1.0**)

## 5. Speed and picture (release 1.2.0)

- [x] Delay fixed on slow links: data rate starts low, climbs while the link keeps up, backs off fast, packets paced. Simulated 1.4 Mbps link: about 1.2 s before, 50–90 ms after
- [x] Every key goes to the Mac while its window is in front; F11 for full screen
- [x] Blur at 60 fps fixed: 30 sharper frames automatically when 60 would be blurry
- [x] Picture sizes 1280×720, 1600×900, 1920×1080 (first tried 960×540 and 1440×810: too soft)
- [x] Sharper stretching through the graphics card (removed again in 1.2.1)

## 6. Fixes (release 1.2.1)

- [x] Sharpening removed: text stretched smoothly again
- [x] Clipboard: text copied before connecting is shared; copying the same text twice no longer skipped; Clipboard line in diagnostics
- [x] Shorter blur after switching apps on a slow link
- [x] Viewer window titled Overscale

## 7. Lock screen and files (release 1.3.0)

- [x] Mac screen stays on while a PC is connected; connecting or input wakes it
- [x] Screen capture restarts by itself if macOS ends it
- [x] Mac app keeps a log: `~/Library/Logs/Overscale/host.log`
- [ ] *Seeing and unlocking the Mac's lock screen from the PC: not tested yet*
- [x] Copy files and pictures on the PC, paste on the Mac (up to 300 MB; folders left out)
- [ ] *Copying from the real Windows clipboard: tested only with a stand-in on the Mac*

## 8. A proper repository (release 1.3.1)

- [x] README with screenshots (made-up addresses and password), download section and quick start
- [x] Repository description and topics on GitHub
- [x] MIT license
- [x] CHANGELOG.md and docs/DECISIONS.md (measurements, reasons, open items)
- [x] Version label in both apps corrected to 1.3

## Looked at and decided against (for now)

- [ ] Relay server or NAT traversal: Tailscale already provides the route
- [ ] RustDesk benchmark and same-network measurement
- [ ] Sound from the Mac
- [ ] VP8 codec: no hardware encoder on the Mac, needs more data than HEVC
- [ ] CPU or GPU selector on Windows: decoding already takes 1.3 ms on the graphics card
- [ ] Android controller app
- [ ] Sharp text when the screen is still: offered, set aside
- [ ] Side-by-side delay test against UU Remote: offered

## 9. After 1.3.1 (not released yet)

- [x] Full screen with no black bars: a Mac without a monitor takes the shape of the PC's screen
- [x] Saved Macs show their status on Windows: ready, on but not started, offline
- [x] Lock, Restart and Power off buttons on Windows
- [x] Unlock Mac with a saved Mac login password
- [ ] *These four are built and tested on the Mac with a simulated PC; not yet run from a real PC*
