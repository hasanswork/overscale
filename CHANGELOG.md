# Changelog

Dates are UTC. Each version is a [release](https://github.com/hasanswork/overscale/releases) with `Overscale_Setup.exe` and `Overscale_Host.dmg`. Update both apps together.

## Not released yet (will be 1.4.0)

- **No black bars in full screen.** The PC sends its screen size when it connects. A Mac with no monitor attached gives its screen the same shape (1920 wide, for example 1920×1200 for a 16:10 laptop) and goes back to 1920×1080 a minute after the PC leaves. A Mac with a real monitor is left alone. The size buttons on Windows show the real sizes.
- **Saved Macs show whether they can be reached:** green = ready, amber = the Mac is on but Overscale Host is not started, grey = offline or out of reach. The line under "Not connected" says the same in words.
- **Lock, Restart and Power off buttons** on Windows while connected. Restart and Power off ask for a second click. The first time, macOS asks on the Mac whether Overscale Host may do this.
- **Unlock Mac:** the Mac's login password can be saved on the PC (encrypted with Windows DPAPI, like the connection password). One click wakes the Mac's screen, types the password and presses Return.
- The version label reads 1.4.

## 1.3.1 (2026-12-18)

- The version label in both apps is correct (1.3; it read 1.0 before).
- Repository: README with screenshots, download and quick start; MIT license; this changelog and `docs/DECISIONS.md`.
- `OVERSCALE_DEMO=waiting|live` shows the Mac window with made-up values and nothing running, for screenshots.
- No change to how the apps work.

## 1.3.0 (2026-12-18)

- Copy files and pictures on the PC, paste on the Mac. Sent when the Mac's screen window comes to the front; up to 300 MB a copy; folders left out; the window title shows the progress.
- The Mac's screen stays on while a PC is connected, and connecting or input wakes a sleeping screen.
- Screen capture restarts by itself if macOS ends it.
- The Mac app keeps a log in `~/Library/Logs/Overscale/host.log`.

## 1.2.1 (2026-12-18)

- Sharpening removed: the picture is stretched smoothly again.
- Clipboard: text copied on the PC before connecting is shared when the Mac's screen window comes to the front; copying the same text twice is no longer skipped; the diagnostics panel has a Clipboard line.
- Shorter blur after a whole-screen change on a slow link: about 10 frames a second for a moment, then 30 until the picture settles.
- The Mac's screen window on Windows is titled Overscale.

## 1.2.0 (2026-12-18)

- Much lower delay on slow links: the data rate starts low, climbs while the link keeps up, backs off within a third of a second, and packets are paced. Simulated 1.4 Mbps link with 85 ms each way: about 1.2 s before, 50–90 ms after.
- Picture size choice on Windows: 1280×720, 1600×900 or 1920×1080.
- 60 means "up to 60": 30 sharper frames when the link cannot keep 60 sharp.
- While the Mac's screen window is in front, every key goes to the Mac. F11 is full screen.
- Sharper stretching through the graphics card (removed again in 1.2.1).

## 1.1.0 (2026-12-18)

- Text clipboard both ways.
- Windows shortcuts mapped to their Mac equivalents (Ctrl+arrows, Home/End, Alt+Tab, Alt+F4, Print Screen and more).
- Clearer picture indicator on Windows, showing the codec.

## 1.0.2 (2026-12-18)

- Files tile always visible on the Mac: send a file, open received files.

## 1.0.1 (2026-12-18)

- Codec chosen for each PC when it connects: HEVC when the PC decodes it in hardware, otherwise H.264.

## 1.0.0 (2026-12-18)

- First public release: Mac host and Windows controller, hardware video, encrypted UDP, local pointer, file transfer, saved Macs with one-click connect, tray, auto-start on both sides, Tailscale status, frame-rate target, own permanent password.
