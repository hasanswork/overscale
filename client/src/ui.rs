//! Windows: connect dialog, main video window with input capture, diagnostics panel.
use crate::net::InputMsg;
use crate::shared::*;
use std::collections::HashSet;
use std::ffi::c_void;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::atomic::AtomicIsize;
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex, RwLock};
use windows::core::{w, PCWSTR};
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::HiDpi::GetDpiForWindow;
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::Shell::{DragAcceptFiles, DragFinish, DragQueryFileW, HDROP};
use windows::Win32::UI::WindowsAndMessaging::*;

struct Ui {
    shared: Arc<Shared>,
    tx: Mutex<Sender<InputMsg>>,
    pressed: Mutex<HashSet<i32>>,
    main: AtomicIsize,
    panel: AtomicIsize,
    hook: AtomicIsize,
    /// Pointer built from the Mac's picture: (picture generation, scale x1000, handle).
    cursor: Mutex<(u32, i32, isize)>,
    /// Set while full screen: the window style and place to go back to.
    full: Mutex<Option<(isize, RECT)>>,
}
/// The session whose window is open. Replaced on every connect.
static UI: RwLock<Option<Arc<Ui>>> = RwLock::new(None);
fn current() -> Option<Arc<Ui>> {
    UI.read().unwrap().clone()
}
const WM_CURSOR_CHANGED: u32 = WM_APP + 1;
/// From the keyboard hook: 1 = F11 (full screen), 2 = Ctrl+Alt+Shift+D (diagnostics).
const WM_LOCAL_KEY: u32 = WM_APP + 2;

/// Called from the network thread when a new pointer picture has arrived.
pub fn cursor_changed(main: isize) {
    if main != 0 {
        unsafe {
            let _ = PostMessageW(Some(hwnd(main)), WM_CURSOR_CHANGED, WPARAM(0), LPARAM(0));
        }
    }
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}
fn hwnd(v: isize) -> HWND {
    HWND(v as *mut c_void)
}
fn send(m: InputMsg) {
    if let Some(ui) = current() {
        let _ = ui.tx.lock().unwrap().send(m);
    }
}

/// The size of this PC's main screen in pixels.
pub fn screen_size() -> (u16, u16) {
    unsafe { (GetSystemMetrics(SM_CXSCREEN).clamp(0, 65535) as u16, GetSystemMetrics(SM_CYSCREEN).clamp(0, 65535) as u16) }
}

/// Power buttons and the Mac login: a list of steps for the Mac (see InputMsg::Script).
pub fn send_script(steps: Vec<(u8, i32, i32)>) {
    send(InputMsg::Script(steps));
}

pub fn message_box(text: &str) {
    unsafe {
        MessageBoxW(None, PCWSTR(wide(text).as_ptr()), w!("Overscale"), MB_OK | MB_ICONERROR);
    }
}

// ------------------------------------------------------------ main window

fn mouse_pos(ui: &Ui, lp: LPARAM) -> (u16, u16) {
    let x = (lp.0 & 0xFFFF) as i16 as i32;
    let y = ((lp.0 >> 16) & 0xFFFF) as i16 as i32;
    let (l, t, r, b) = *ui.shared.dest.lock().unwrap();
    let (w, h) = ((r - l - 1).max(1) as f64, (b - t - 1).max(1) as f64);
    let nx = (((x - l) as f64 / w).clamp(0.0, 1.0) * 65535.0) as u16;
    let ny = (((y - t) as f64 / h).clamp(0.0, 1.0) * 65535.0) as u16;
    (nx.min(65534), ny.min(65534))
}

fn key_event(ui: &Ui, vk: i32, down: bool) {
    let mut pressed = ui.pressed.lock().unwrap();
    if down {
        pressed.insert(vk);
    } else {
        pressed.remove(&vk);
    }
    drop(pressed);
    send(InputMsg::Event(2, vk, down as i32));
}

fn release_all(ui: &Ui) {
    let keys: Vec<i32> = ui.pressed.lock().unwrap().drain().collect();
    for vk in keys {
        send(InputMsg::Event(2, vk, 0));
    }
}

unsafe fn place_panel(ui: &Ui) {
    let (main, panel) = (hwnd(ui.main.load(Relaxed)), hwnd(ui.panel.load(Relaxed)));
    if panel.0.is_null() {
        return;
    }
    let mut p = POINT { x: 0, y: 0 };
    let _ = ClientToScreen(main, &mut p);
    let show = ui.shared.panel_on.load(Relaxed) && !IsIconic(main).as_bool() && IsWindowVisible(main).as_bool();
    let flags = SWP_NOACTIVATE | SWP_NOZORDER | if show { SWP_SHOWWINDOW } else { SWP_HIDEWINDOW };
    let _ = SetWindowPos(panel, None, p.x + 10, p.y + 10, 640, 236, flags);
}

unsafe extern "system" fn main_proc(h: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    let Some(ui) = current() else { return DefWindowProcW(h, msg, wp, lp) };
    if ui.main.load(Relaxed) != h.0 as isize {
        return DefWindowProcW(h, msg, wp, lp); // a window from an earlier session, closing
    }
    let ui = &*ui;
    match msg {
        WM_SIZE => {
            ui.shared.client_w.store((lp.0 & 0xFFFF) as u32, Relaxed);
            ui.shared.client_h.store(((lp.0 >> 16) & 0xFFFF) as u32, Relaxed);
            ui.shared.resized.store(true, Relaxed);
            place_panel(ui);
            LRESULT(0)
        }
        WM_MOVE => {
            place_panel(ui);
            LRESULT(0)
        }
        WM_PAINT => {
            let _ = ValidateRect(Some(h), None);
            ui.shared.redraw.store(true, Relaxed);
            LRESULT(0)
        }
        WM_ERASEBKGND => LRESULT(1),
        WM_SETCURSOR if (lp.0 & 0xFFFF) as u32 == HTCLIENT => {
            // The pointer is drawn here, on this PC, using the Mac's pointer picture: it follows the
            // mouse at once instead of trailing by the network delay.
            SetCursor(Some(remote_cursor(ui)));
            LRESULT(1)
        }
        WM_CURSOR_CHANGED => {
            let c = remote_cursor(ui);
            let mut p = POINT::default();
            if GetCursorPos(&mut p).is_ok() && WindowFromPoint(p) == h {
                SetCursor(Some(c));
            }
            LRESULT(0)
        }
        WM_MOUSEMOVE => {
            let (x, y) = mouse_pos(ui, lp);
            send(InputMsg::Move(x, y));
            LRESULT(0)
        }
        WM_LBUTTONDOWN | WM_RBUTTONDOWN | WM_MBUTTONDOWN | WM_LBUTTONUP | WM_RBUTTONUP | WM_MBUTTONUP => {
            let (button, down) = match msg {
                WM_LBUTTONDOWN => (0, true),
                WM_LBUTTONUP => (0, false),
                WM_RBUTTONDOWN => (1, true),
                WM_RBUTTONUP => (1, false),
                WM_MBUTTONDOWN => (2, true),
                _ => (2, false),
            };
            if down {
                SetCapture(h);
            } else {
                let _ = ReleaseCapture();
            }
            let (x, y) = mouse_pos(ui, lp);
            send(InputMsg::Move(x, y));
            send(InputMsg::Event(1, button, down as i32));
            LRESULT(0)
        }
        WM_MOUSEWHEEL => {
            send(InputMsg::Event(3, 0, ((wp.0 >> 16) & 0xFFFF) as i16 as i32));
            LRESULT(0)
        }
        WM_MOUSEHWHEEL => {
            send(InputMsg::Event(3, ((wp.0 >> 16) & 0xFFFF) as i16 as i32, 0));
            LRESULT(0)
        }
        WM_KEYDOWN | WM_SYSKEYDOWN | WM_KEYUP | WM_SYSKEYUP => {
            let down = msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN;
            let mut vk = wp.0 as i32;
            let scan = ((lp.0 >> 16) & 0xFF) as u32;
            let extended = (lp.0 >> 24) & 1 != 0;
            // Tell left from right for the modifier keys.
            if vk == VK_SHIFT.0 as i32 {
                vk = MapVirtualKeyW(scan, MAPVK_VSC_TO_VK_EX) as i32;
            } else if vk == VK_CONTROL.0 as i32 {
                vk = if extended { VK_RCONTROL.0 } else { VK_LCONTROL.0 } as i32;
            } else if vk == VK_MENU.0 as i32 {
                vk = if extended { VK_RMENU.0 } else { VK_LMENU.0 } as i32;
            }
            // Local shortcut: F11 switches full screen on and off.
            if vk == VK_F11.0 as i32 {
                if down && (lp.0 >> 30) & 1 == 0 {
                    toggle_full(ui);
                }
                return LRESULT(0);
            }
            // Local shortcut: Ctrl+Alt+Shift+D shows or hides the diagnostics panel.
            let held = |k: VIRTUAL_KEY| GetKeyState(k.0 as i32) < 0;
            if vk == 'D' as i32 && held(VK_CONTROL) && held(VK_MENU) && held(VK_SHIFT) {
                if down && (lp.0 >> 30) & 1 == 0 {
                    ui.shared.panel_on.fetch_xor(true, Relaxed);
                    place_panel(ui);
                }
                return LRESULT(0);
            }
            key_event(ui, vk, down);
            LRESULT(0)
        }
        WM_DROPFILES => {
            // Files dropped on the Mac's screen are sent to the Mac's Downloads folder.
            let drop = HDROP(wp.0 as *mut c_void);
            let count = DragQueryFileW(drop, u32::MAX, None);
            for i in 0..count {
                let mut buf = [0u16; 1024];
                let len = DragQueryFileW(drop, i, Some(&mut buf)) as usize;
                let path = String::from_utf16_lossy(&buf[..len.min(buf.len())]);
                crate::files::send(&ui.shared, path.into());
            }
            DragFinish(drop);
            LRESULT(0)
        }
        WM_LOCAL_KEY => {
            if wp.0 == 1 {
                toggle_full(ui);
            } else {
                ui.shared.panel_on.fetch_xor(true, Relaxed);
                place_panel(ui);
            }
            LRESULT(0)
        }
        WM_ACTIVATE => {
            // Windows drops a keyboard hook that was ever slow to answer; put it back each time
            // this window comes to the front, so the keys never start leaking to Windows.
            if (wp.0 & 0xFFFF) != 0 {
                ui.shared.clip_push.store(true, Relaxed);
                let old = ui.hook.swap(0, Relaxed);
                if old != 0 {
                    let _ = UnhookWindowsHookEx(HHOOK(old as *mut c_void));
                }
                let inst = GetModuleHandleW(None).ok().map(|m| HINSTANCE(m.0));
                if let Ok(nh) = SetWindowsHookExW(WH_KEYBOARD_LL, Some(key_hook), inst, 0) {
                    ui.hook.store(nh.0 as isize, Relaxed);
                }
            }
            DefWindowProcW(h, msg, wp, lp)
        }
        WM_SYSCHAR => LRESULT(0),
        WM_SYSCOMMAND if (wp.0 & 0xFFF0) == SC_KEYMENU as usize => LRESULT(0),
        WM_KILLFOCUS => {
            release_all(ui);
            DefWindowProcW(h, msg, wp, lp)
        }
        WM_TIMER => {
            let title = ui.shared.title.lock().unwrap().clone();
            if !title.is_empty() {
                let _ = SetWindowTextW(h, PCWSTR(wide(&title).as_ptr()));
            }
            place_panel(ui);
            let _ = InvalidateRect(Some(hwnd(ui.panel.load(Relaxed))), None, false);
            LRESULT(0)
        }
        WM_DESTROY => {
            release_all(ui);
            let hook = ui.hook.swap(0, Relaxed);
            if hook != 0 {
                let _ = UnhookWindowsHookEx(HHOOK(hook as *mut c_void));
            }
            let old = std::mem::take(&mut *ui.cursor.lock().unwrap());
            if old.2 != 0 {
                let _ = DestroyIcon(HICON(old.2 as *mut c_void));
            }
            // Ends the session: the network and video threads stop, the launcher goes back to Off.
            ui.shared.quit.store(true, Relaxed);
            LRESULT(0)
        }
        _ => DefWindowProcW(h, msg, wp, lp),
    }
}

unsafe extern "system" fn panel_proc(h: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    match msg {
        WM_PAINT => {
            let mut ps = PAINTSTRUCT::default();
            let dc = BeginPaint(h, &mut ps);
            let mut rc = RECT::default();
            let _ = GetClientRect(h, &mut rc);
            FillRect(dc, &rc, HBRUSH(GetStockObject(BLACK_BRUSH).0));
            let text = current().map(|u| u.shared.panel.lock().unwrap().clone()).unwrap_or_default();
            let text = if text.is_empty() { "Connecting...".to_string() } else { text };
            let font = CreateFontW(15, 0, 0, 0, 400, 0, 0, 0, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                                   CLEARTYPE_QUALITY, 49 /* fixed pitch, modern */, w!("Consolas"));
            let old = SelectObject(dc, font.into());
            SetBkMode(dc, TRANSPARENT);
            SetTextColor(dc, COLORREF(0x0078FF78));
            let mut r = RECT { left: 10, top: 8, right: rc.right - 6, bottom: rc.bottom - 6 };
            let mut buf: Vec<u16> = text.encode_utf16().collect();
            DrawTextW(dc, &mut buf, &mut r, DT_LEFT | DT_NOPREFIX);
            SelectObject(dc, old);
            let _ = DeleteObject(font.into());
            let _ = EndPaint(h, &ps);
            LRESULT(0)
        }
        WM_ERASEBKGND => LRESULT(1),
        _ => DefWindowProcW(h, msg, wp, lp),
    }
}

/// Catches keys Windows would otherwise keep for itself (Win, Alt+Tab, Alt+Esc, Ctrl+Esc)
/// while the video window is in front, and sends them to the Mac instead.
/// While the Mac's screen window is in front, every key goes to the Mac and Windows sees none of
/// them: Alt+Tab, the Windows key, Alt+F4, Ctrl+Esc and the rest act on the Mac only. F11 is kept
/// here to leave or enter full screen (and Ctrl+Alt+Shift+D for the diagnostics). Windows does not
/// let any program take Ctrl+Alt+Del or Win+L.
unsafe extern "system" fn key_hook(code: i32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    if code == HC_ACTION as i32 {
        if let Some(ui) = current() {
            let ui = &*ui;
            let main = ui.main.load(Relaxed);
            if main != 0 && GetForegroundWindow().0 as isize == main {
                let k = &*(lp.0 as *const KBDLLHOOKSTRUCT);
                let vk = k.vkCode as i32;
                let down = wp.0 as u32 == WM_KEYDOWN || wp.0 as u32 == WM_SYSKEYDOWN;
                // Keys typed by programs (not the keyboard) are left alone.
                if k.flags.0 & LLKHF_INJECTED.0 != 0 {
                    return CallNextHookEx(None, code, wp, lp);
                }
                let first = down && !ui.pressed.lock().unwrap().contains(&vk);
                if vk == VK_F11.0 as i32 {
                    if first {
                        ui.pressed.lock().unwrap().insert(vk);
                        let _ = PostMessageW(Some(hwnd(main)), WM_LOCAL_KEY, WPARAM(1), LPARAM(0));
                    } else if !down {
                        ui.pressed.lock().unwrap().remove(&vk);
                    }
                    return LRESULT(1);
                }
                let held = |k: VIRTUAL_KEY| GetAsyncKeyState(k.0 as i32) < 0;
                if vk == 'D' as i32 && held(VK_CONTROL) && held(VK_MENU) && held(VK_SHIFT) {
                    if first {
                        let _ = PostMessageW(Some(hwnd(main)), WM_LOCAL_KEY, WPARAM(2), LPARAM(0));
                    }
                    return LRESULT(1);
                }
                key_event(ui, vk, down);
                return LRESULT(1);
            }
        }
    }
    CallNextHookEx(None, code, wp, lp)
}

/// Builds a Windows pointer from the Mac's pointer picture, scaled like the video. Falls back to
/// the normal arrow until the first picture arrives.
unsafe fn remote_cursor(ui: &Ui) -> HCURSOR {
    let arrow = LoadCursorW(None, IDC_ARROW).unwrap_or_default();
    let gen = ui.shared.cursor_gen.load(Relaxed);
    let vw = ui.shared.width.load(Relaxed);
    let (l, _, r, _) = *ui.shared.dest.lock().unwrap();
    if gen == 0 || vw == 0 || r <= l {
        return arrow;
    }
    let Some(shape) = ui.shared.cursor.lock().unwrap().clone() else { return arrow };
    // Size: as large as it looks on the Mac's picture, but never smaller than a normal pointer on
    // this PC's screen (the Mac's size in points, times this display's scaling).
    let scale = (r - l) as f64 / vw as f64;
    let dpi = (GetDpiForWindow(hwnd(ui.main.load(Relaxed))).max(96) as f64) / 96.0;
    let natural = shape.bw as f64 / 2.0 * dpi;
    let grow = (shape.lw as f64 * scale).max(natural) / (shape.lw.max(1) as f64);
    let tw = ((shape.lw as f64 * grow).round() as i32).clamp(8, 256);
    let th = ((shape.lh as f64 * grow).round() as i32).clamp(8, 256);
    let key = (gen, tw);
    let mut cache = ui.cursor.lock().unwrap();
    if (cache.0, cache.1) == key && cache.2 != 0 {
        return HCURSOR(cache.2 as *mut c_void);
    }
    // Bilinear resample, RGBA -> BGRA.
    let mut bgra = vec![0u8; (tw * th * 4) as usize];
    let (sw, sh) = (shape.bw as f64, shape.bh as f64);
    let px = |x: i32, y: i32, c: usize| -> f64 {
        let x = x.clamp(0, shape.bw as i32 - 1) as usize;
        let y = y.clamp(0, shape.bh as i32 - 1) as usize;
        shape.rgba[(y * shape.bw as usize + x) * 4 + c] as f64
    };
    for y in 0..th {
        for x in 0..tw {
            let fx = (x as f64 + 0.5) * sw / tw as f64 - 0.5;
            let fy = (y as f64 + 0.5) * sh / th as f64 - 0.5;
            let (x0, y0) = (fx.floor() as i32, fy.floor() as i32);
            let (ax, ay) = (fx - x0 as f64, fy - y0 as f64);
            let o = ((y * tw + x) * 4) as usize;
            for (c, d) in [(2usize, 0usize), (1, 1), (0, 2), (3, 3)] {
                let v = px(x0, y0, c) * (1.0 - ax) * (1.0 - ay)
                    + px(x0 + 1, y0, c) * ax * (1.0 - ay)
                    + px(x0, y0 + 1, c) * (1.0 - ax) * ay
                    + px(x0 + 1, y0 + 1, c) * ax * ay;
                bgra[o + d] = v.round().clamp(0.0, 255.0) as u8;
            }
        }
    }
    let mask_bytes = vec![0u8; (((tw + 15) / 16) * 2 * th) as usize];
    let color = CreateBitmap(tw, th, 1, 32, Some(bgra.as_ptr() as *const c_void));
    let mask = CreateBitmap(tw, th, 1, 1, Some(mask_bytes.as_ptr() as *const c_void));
    let info = ICONINFO {
        fIcon: false.into(),
        xHotspot: ((shape.hot_x as f64 * tw as f64 / sw).round() as u32).min(tw as u32 - 1),
        yHotspot: ((shape.hot_y as f64 * th as f64 / sh).round() as u32).min(th as u32 - 1),
        hbmMask: mask,
        hbmColor: color,
    };
    let made = CreateIconIndirect(&info);
    let _ = DeleteObject(color.into());
    let _ = DeleteObject(mask.into());
    let Ok(icon) = made else { return arrow };
    if cache.2 != 0 {
        let _ = DestroyIcon(HICON(cache.2 as *mut c_void));
    }
    *cache = (key.0, key.1, icon.0 as isize);
    HCURSOR(icon.0)
}

/// Creates the Mac-screen window (hidden until the connection is up) and the numbers panel.
pub fn create(shared: Arc<Shared>, tx: Sender<InputMsg>) -> Option<isize> {
    unsafe {
        let inst: HINSTANCE = GetModuleHandleW(None).ok()?.into();
        let ui = Arc::new(Ui {
            shared: shared.clone(),
            tx: Mutex::new(tx),
            pressed: Mutex::new(HashSet::new()),
            main: AtomicIsize::new(0),
            panel: AtomicIsize::new(0),
            hook: AtomicIsize::new(0),
            cursor: Mutex::new((0, 0, 0)),
            full: Mutex::new(None),
        });
        *UI.write().unwrap() = Some(ui.clone());
        // Registering twice (second connect) fails harmlessly.
        RegisterClassW(&WNDCLASSW {
            lpfnWndProc: Some(main_proc),
            hInstance: inst,
            lpszClassName: w!("RDMain"),
            hCursor: LoadCursorW(None, IDC_ARROW).unwrap_or_default(),
            hbrBackground: HBRUSH(GetStockObject(BLACK_BRUSH).0),
            hIcon: LoadIconW(Some(inst), PCWSTR(1 as *const u16)).unwrap_or_default(),
            ..Default::default()
        });
        RegisterClassW(&WNDCLASSW {
            lpfnWndProc: Some(panel_proc),
            hInstance: inst,
            lpszClassName: w!("RDPanel"),
            ..Default::default()
        });
        let main = CreateWindowExW(
            WINDOW_EX_STYLE(0), w!("RDMain"), w!("Overscale - your Mac (F11: full screen)"),
            WS_OVERLAPPEDWINDOW, CW_USEDEFAULT, CW_USEDEFAULT, 1296, 759, None, None, Some(inst), None,
        ).ok()?;
        ui.main.store(main.0 as isize, Relaxed);
        shared.main_hwnd.store(main.0 as isize, Relaxed);
        // Owned pop-up: floats over the video, never takes focus, clicks pass through it.
        let panel = CreateWindowExW(
            WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW,
            w!("RDPanel"), w!(""), WS_POPUP, 0, 0, 640, 236, Some(main), None, Some(inst), None,
        ).ok()?;
        let _ = SetLayeredWindowAttributes(panel, COLORREF(0), 205, LWA_ALPHA);
        ui.panel.store(panel.0 as isize, Relaxed);
        let mut rc = RECT::default();
        let _ = GetClientRect(main, &mut rc);
        shared.client_w.store(rc.right as u32, Relaxed);
        shared.client_h.store(rc.bottom as u32, Relaxed);
        DragAcceptFiles(main, true);
        SetTimer(Some(main), 1, 500, None);
        if let Ok(h) = SetWindowsHookExW(WH_KEYBOARD_LL, Some(key_hook), Some(inst), 0) {
            ui.hook.store(h.0 as isize, Relaxed);
        }
        Some(main.0 as isize)
    }
}

/// Shows the Mac-screen window and brings it to the front.
pub fn show(main: isize) {
    unsafe {
        let _ = ShowWindow(hwnd(main), SW_SHOW);
        let _ = SetForegroundWindow(hwnd(main));
        if let Some(ui) = current() {
            place_panel(&ui);
        }
    }
}

pub fn destroy(main: isize) {
    unsafe {
        let _ = DestroyWindow(hwnd(main));
    }
}

/// Turns the numbers panel on or off for the open session.
pub fn refresh_panel() {
    if let Some(ui) = current() {
        unsafe { place_panel(&ui) };
    }
}

/// Full screen on or off: no title bar, the whole monitor.
unsafe fn toggle_full(ui: &Ui) {
    let h = hwnd(ui.main.load(Relaxed));
    let saved = ui.full.lock().unwrap().take();
    if let Some((style, rc)) = saved {
        SetWindowLongPtrW(h, GWL_STYLE, style);
        let _ = SetWindowPos(h, None, rc.left, rc.top, rc.right - rc.left, rc.bottom - rc.top, SWP_NOZORDER | SWP_FRAMECHANGED);
        return;
    }
    let style = GetWindowLongPtrW(h, GWL_STYLE);
    let mut rc = RECT::default();
    let _ = GetWindowRect(h, &mut rc);
    let mut mi = MONITORINFO { cbSize: std::mem::size_of::<MONITORINFO>() as u32, ..Default::default() };
    if GetMonitorInfoW(MonitorFromWindow(h, MONITOR_DEFAULTTONEAREST), &mut mi).as_bool() {
        *ui.full.lock().unwrap() = Some((style, rc));
        SetWindowLongPtrW(h, GWL_STYLE, (WS_POPUP | WS_VISIBLE).0 as isize);
        let m = mi.rcMonitor;
        let _ = SetWindowPos(h, Some(HWND_TOP), m.left, m.top, m.right - m.left, m.bottom - m.top, SWP_FRAMECHANGED);
    }
}

/// From the launcher's Full screen button.
pub fn fullscreen() {
    if let Some(ui) = current() {
        unsafe {
            toggle_full(&ui);
            let _ = SetForegroundWindow(hwnd(ui.main.load(Relaxed)));
        }
    }
}
