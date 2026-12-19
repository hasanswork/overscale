# Decisions, measurements and open ideas

Why things are the way they are, what was tried and dropped, and what could come next. Last updated 2026-12-19.

## Where the time goes

Measured on a real connection over Tailscale (direct), about 1.4 Mbps, about 146 ms round trip, 1920×1080:

| Step | Time for one frame |
|---|---|
| Encode on the Mac's video chip (HEVC) | 6.5 ms |
| Decode on the PC's graphics card (Intel UHD) | 1.3 ms |
| Draw on the PC | 1.2 ms |
| Network | about 70 ms |
| Total, Mac's display time to the PC's Present | about 77 ms |

Encode, decode and draw together are 9 ms. The connection decides both the delay and the sharpness, so work on the codec path gains little; work on rate control and on what is sent gains a lot.

## Decided

| Topic | Decision | Reason |
|---|---|---|
| Codec | HEVC when the PC has hardware HEVC decode, otherwise H.264. No manual choice. | On this encoder HEVC measured 35.3 dB against 33.8 dB for H.264 at 3 Mbps, with the same 6 ms encode time. |
| VP8 | Not added. | No hardware VP8 encoder on the Mac; needs more data than H.264 for the same picture. |
| AV1 | Not added. | No hardware AV1 encoder on the Mac used for development. |
| CPU or GPU choice on Windows | Not added; the app picks the graphics card and falls back by itself. | Decode is 1.3 ms on integrated graphics; a CPU mode would only be slower. |
| Sharpening when stretching | Removed in 1.2.1 (the code is still there, switched off by `SHARPEN` in `client/src/video.rs`). | Edge enhancement and GPU super resolution gave text hard, haloed edges. |
| Picture sizes | 1280×720, 1600×900, 1920×1080. | 960×540 and 1440×810 were too soft when stretched. |
| Frame rate | "60" means up to 60, with automatic 30 when a frame would get less than about 0.03 bits a pixel. | A fixed 60 on a slow link halves the data for each frame and blurs everything. |
| Big screen change on a slow link | About 10 frames a second for 1.2 s, then 30 until the picture settles. | A whole new screen is more data than a slow link carries in one frame; fewer, larger frames clear it in fewer steps. |
| Re-sending a still frame at higher quality (whole frame) | Tried, dropped. | Gained only about 1.3 dB. |
| Pointer | Drawn by the PC at the local mouse position; the video carries none. | The pointer then moves with no network delay. |
| Keys | Every key goes to the Mac while its window is in front; F11 and Ctrl+Alt+Shift+D stay local. | Alt+Tab and the Windows key otherwise act on Windows. |
| Clipboard files and pictures | Sent when the Mac's screen window comes to the front, not at copy time. | Copying a file on the PC for some other purpose must not upload it. |
| Black bars in full screen | A Mac with no monitor gets a screen in the PC's proportions (CGVirtualDisplay), 1920 wide, removed a minute after the PC leaves. | The alternatives lose something: cropping cuts the picture, stretching distorts it. A Mac with a real monitor is never changed. CGVirtualDisplay is not a public macOS interface, so each step is looked up at run time and a missing piece only keeps the usual shape. |
| Mac login password on the PC | Optional, saved only when asked, encrypted with Windows DPAPI for that Windows account, sent to the Mac as typed characters inside the encrypted link. Never logged. | Typing a long password on every unlock is the main annoyance of a locked Mac. Anyone who can use that Windows account can unlock the Mac. |
| Restart and Power off | Sent to loginwindow as the Apple menu does, after a second click on the PC. | No "are you sure" on the Mac, which nobody could answer from a closed session. Power off cannot be undone from the PC. |
| Reachability of saved Macs | A short TCP connection to the Overscale port every few seconds while not connected. | Tells "off or unreachable" from "on, but Overscale Host not started" without needing the password. |
| Relay server, NAT traversal | Not built. | Tailscale already provides the route. |
| Sound from the Mac | Not built. | Not needed for now. |
| Android controller | Not built. | Would be a new app (video decode, touch as mouse, on-screen keyboard). |

## Open

- **Lock, Restart, Power off and Unlock from the PC** are built but not yet run for real: macOS reports it will ask once on the Mac before allowing restart and power off, and Unlock depends on the lock screen accepting typed keys (see next item).
- **Screen shape:** tested with a simulated 1920×1200 PC (Mac switched to 1920×1200 and back, no lost frames); not yet seen on the real laptop.
- **Lock screen.** The Mac now stays awake while connected and capture restarts if macOS ends it, but it is not yet known whether the lock screen itself is visible and whether a password can be typed into it from the PC. If macOS hides it from a normal app, this needs a system-level helper. To check: lock the Mac while connected, then read `~/Library/Logs/Overscale/host.log` (lines starting `lock:` and `capture:`).
- **Files and pictures from the real Windows clipboard** have only been tested with a stand-in on the Mac.
- **Sharp text when the screen is still.** Use idle moments to refine only the parts of the picture that are still soft. The whole-frame version gained too little; a region-based version has not been tried. This is the one change expected to visibly help a slow link.
- Pictures and files copied on the Mac cannot be pasted on the PC (text can).
- Smoother scrolling (finer wheel steps), automatic reconnect after a drop, choosing between several Mac displays.

## Finding out what happened

- **Mac:** `~/Library/Logs/Overscale/host.log`, started afresh at each launch. One line a second while connected (frame rate, data rate, delay, loss), plus events: `capture:`, `encoder:`, `frame rate:`, `big screen change`, `clipboard:`, `files:`, `lock:`, `power:`.
- **Windows:** `rdclient.log` next to the installed .exe, and the diagnostics panel (Ctrl+Alt+Shift+D) with Stream, Decoder, Scaling, Clipboard and GPU lines.
- **Simulated slow link** (no PC needed): `RD_SIM_KBPS=1400 RD_SIM_DELAY_MS=85 RD_QUALITY=3 rdhost --probe 127.0.0.1:47800 --password X --seconds 15` against a running `rdhost`.
