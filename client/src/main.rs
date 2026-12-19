//! Overscale for Windows: control your Mac from this PC.
//! The small launcher window is a web view in the AirMic style; the Mac's screen opens in its own
//! Direct3D window once the connection is up. Closing the launcher keeps the app in the tray.
//! The same .exe is also its own setup program (see install.rs).
#![windows_subsystem = "windows"]

mod clip;
mod files;
mod gpu;
mod install;
mod net;
mod probe;
mod proto;
mod settings;
mod shared;
mod sysmon;
mod tailscale;
mod ui;
mod video;

use shared::Shared;
use std::net::ToSocketAddrs;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::{mpsc, Arc};
use std::time::{Duration, Instant};
use tao::dpi::LogicalSize;
use tao::event::{Event, StartCause, WindowEvent};
use tao::event_loop::{ControlFlow, EventLoopBuilder};
use tao::platform::windows::{WindowBuilderExtWindows, WindowExtWindows};
use tao::window::{Icon, Window, WindowBuilder};
use tray_icon::menu::{Menu, MenuEvent, MenuItem};
use tray_icon::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use windows::core::{w, PWSTR};
use windows::Win32::Foundation::{GetLastError, ERROR_ALREADY_EXISTS, HWND};
use wry::{WebContext, WebViewBuilder};

const HTML: &str = include_str!("launcher.html");
const ICON_PNG: &[u8] = include_bytes!("../icon-256.png");

struct Session {
    shared: Arc<Shared>,
    hwnd: isize,
    started: Instant,
    shown: bool,
}

fn icon_rgba() -> Option<(Vec<u8>, u32, u32)> {
    let mut reader = png::Decoder::new(std::io::Cursor::new(ICON_PNG)).read_info().ok()?;
    let mut buf = vec![0; reader.output_buffer_size()?];
    let info = reader.next_frame(&mut buf).ok()?;
    buf.truncate(info.buffer_size());
    Some((buf, info.width, info.height))
}

pub(crate) fn icon() -> Option<Icon> {
    let (rgba, w, h) = icon_rgba()?;
    Icon::from_rgba(rgba, w, h).ok()
}

pub(crate) fn js_string(s: &str) -> String {
    let mut out = String::from("\"");
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' | '\r' => out.push(' '),
            '<' => out.push_str("\\u003c"),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

/// Rounded corners on Windows 11 (ignored on Windows 10).
pub(crate) fn round_corners(window: &Window) {
    use windows::Win32::Graphics::Dwm::{DwmSetWindowAttribute, DWMWA_WINDOW_CORNER_PREFERENCE, DWMWCP_ROUND};
    let pref = DWMWCP_ROUND;
    unsafe {
        let _ = DwmSetWindowAttribute(
            HWND(window.hwnd() as *mut _),
            DWMWA_WINDOW_CORNER_PREFERENCE,
            &pref as *const _ as *const _,
            std::mem::size_of_val(&pref) as u32,
        );
    }
}

fn start_session(host: &str, password: &str, overlay: bool, fps: u32, quality: u32) -> Result<Session, String> {
    let target = if host.contains(':') { host.to_string() } else { format!("{host}:47800") };
    let addr = target
        .to_socket_addrs()
        .ok()
        .and_then(|mut a| a.find(|x| x.is_ipv4()))
        .ok_or_else(|| format!("\"{host}\" is not an address this PC can find."))?;
    let shared = Arc::new(Shared::default());
    shared.last_packet_us.store(shared::now_us(), Relaxed);
    shared.panel_on.store(overlay, Relaxed);
    shared.fps_cap.store(fps, Relaxed);
    shared.quality.store(quality, Relaxed);
    let (frame_tx, frame_rx) = mpsc::channel();
    let (input_tx, input_rx) = mpsc::channel();
    let hwnd = ui::create(shared.clone(), input_tx).ok_or("Could not create the window.")?;
    net::start(addr, password, shared.clone(), frame_tx, input_rx).map_err(|e| format!("Network start failed: {e}"))?;
    files::start(addr, password, shared.clone());
    video::start(hwnd, shared.clone(), frame_rx);
    *tailscale::TARGET.lock().unwrap() = addr.ip().to_string();
    Ok(Session { shared, hwnd, started: Instant::now(), shown: false })
}

fn end_session(session: &mut Option<Session>) {
    if let Some(s) = session.take() {
        ui::destroy(s.hwnd);
    }
    tailscale::TARGET.lock().unwrap().clear();
}

/// Asks which file to send. Returns None when the dialog is cancelled.
fn pick_file(owner: &Window) -> Option<std::path::PathBuf> {
    use windows::Win32::UI::Controls::Dialogs::{GetOpenFileNameW, OFN_EXPLORER, OFN_FILEMUSTEXIST, OFN_NOCHANGEDIR, OPENFILENAMEW};
    let mut buf = [0u16; 2048];
    let mut ofn = OPENFILENAMEW {
        lStructSize: std::mem::size_of::<OPENFILENAMEW>() as u32,
        hwndOwner: HWND(owner.hwnd() as *mut _),
        lpstrFile: PWSTR(buf.as_mut_ptr()),
        nMaxFile: buf.len() as u32,
        lpstrTitle: w!("Send a file to the Mac"),
        Flags: OFN_EXPLORER | OFN_FILEMUSTEXIST | OFN_NOCHANGEDIR,
        ..Default::default()
    };
    if unsafe { GetOpenFileNameW(&mut ofn) }.as_bool() {
        let len = buf.iter().position(|&c| c == 0).unwrap_or(0);
        Some(String::from_utf16_lossy(&buf[..len]).into())
    } else {
        None
    }
}

/// Only one Overscale runs at a time. A second start brings the first one's window back.
fn already_running() -> bool {
    use windows::Win32::System::Threading::CreateMutexW;
    use windows::Win32::UI::WindowsAndMessaging::{FindWindowW, SetForegroundWindow, ShowWindow, SW_RESTORE, SW_SHOW};
    unsafe {
        let _mutex = CreateMutexW(None, false, w!("OverscaleSingleInstance"));
        if GetLastError() != ERROR_ALREADY_EXISTS {
            std::mem::forget(_mutex);
            return false;
        }
        if let Ok(h) = FindWindowW(None, w!("Overscale")) {
            let _ = ShowWindow(h, SW_SHOW);
            let _ = ShowWindow(h, SW_RESTORE);
            let _ = SetForegroundWindow(h);
        }
        true
    }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.iter().any(|a| a == "--uninstall") {
        install::uninstall();
        return;
    }
    if install::is_setup() {
        install::run_setup();
        return;
    }
    let startup = args.iter().any(|a| a == "--startup");
    if already_running() {
        return;
    }
    shared::log("---- Overscale start ----");
    unsafe {
        // 1 ms timer resolution, so the 4 ms input tick is really 4 ms.
        windows::Win32::Media::timeBeginPeriod(1);
    }
    let mut cfg = settings::load();
    tailscale::start();
    *probe::HOSTS.lock().unwrap() = cfg.macs.iter().map(|(h, _)| h.clone()).collect();
    probe::start();

    let event_loop = EventLoopBuilder::<String>::with_user_event().build();
    let proxy = event_loop.create_proxy();
    let window = WindowBuilder::new()
        .with_title("Overscale")
        .with_decorations(false)
        .with_undecorated_shadow(true)
        .with_resizable(false)
        .with_inner_size(LogicalSize::new(800.0, 720.0))
        .with_window_icon(icon())
        .with_visible(!startup) // started with Windows: wait quietly in the tray
        .build(&event_loop)
        .expect("window");
    round_corners(&window);

    let mut context = WebContext::new(Some(settings::dir().join("webview")));
    let webview = match WebViewBuilder::new_with_web_context(&mut context)
        .with_html(HTML)
        .with_ipc_handler(move |req| {
            let _ = proxy.send_event(req.body().clone());
        })
        .build(&window)
    {
        Ok(w) => w,
        Err(e) => {
            ui::message_box(&format!(
                "Overscale needs Microsoft Edge WebView2, which is missing on this PC.\n\nInstall \"WebView2 Runtime\" from Microsoft, then open Overscale again.\n\n({e})"
            ));
            return;
        }
    };

    // Tray icon: the app keeps running there after the window is closed.
    let menu = Menu::new();
    let open_item = MenuItem::new("Open Overscale", true, None);
    let quit_item = MenuItem::new("Quit Overscale", true, None);
    let _ = menu.append_items(&[&open_item, &quit_item]);
    let mut tray_builder = TrayIconBuilder::new().with_menu(Box::new(menu)).with_tooltip("Overscale").with_menu_on_left_click(false);
    if let Some((rgba, w, h)) = icon_rgba() {
        if let Ok(i) = tray_icon::Icon::from_rgba(rgba, w, h) {
            tray_builder = tray_builder.with_icon(i);
        }
    }
    let tray = tray_builder.build().ok();

    let mut session: Option<Session> = None;
    let mut was_connected = false;
    let mut message = String::new(); // shown under the headline while Off or Failed
    let mut failed = false;
    let mut last_push = String::new();
    let mut pending: Option<(String, String)> = None; // being tried; saved once it connects
    let mut current_host = String::new(); // the Mac of this session

    event_loop.run(move |event, _, control_flow| {
        let _keep = &tray;
        *control_flow = ControlFlow::WaitUntil(Instant::now() + Duration::from_millis(250));
        let show_window = |w: &Window| {
            w.set_visible(true);
            w.set_minimized(false);
            w.set_focus();
        };
        match event {
            Event::UserEvent(msg) => {
                let mut parts = msg.split('\n');
                match parts.next().unwrap_or("") {
                    "ready" => {
                        let saved: Vec<String> = cfg.macs.iter().map(|(h, _)| js_string(h)).collect();
                        let _ = webview.evaluate_script(&format!(
                            "init({{host:{},saved:[{}],overlay:{},autostart:{},fps:{},quality:{}}})",
                            js_string(&cfg.host),
                            saved.join(","),
                            cfg.overlay,
                            install::autostart(),
                            cfg.fps,
                            cfg.quality
                        ));
                        last_push.clear();
                    }
                    "drag" => {
                        let _ = window.drag_window();
                    }
                    "min" => window.set_minimized(true),
                    // Closing the window does not end the connection: the app stays in the tray.
                    "close" => window.set_visible(false),
                    "overlay" => {
                        cfg.overlay = parts.next() == Some("1");
                        settings::save(&cfg);
                        if let Some(s) = &session {
                            s.shared.panel_on.store(cfg.overlay, Relaxed);
                            ui::refresh_panel();
                        }
                    }
                    "autostart" => install::set_autostart(parts.next() == Some("1")),
                    "fps" => {
                        cfg.fps = if parts.next() == Some("30") { 30 } else { 60 };
                        settings::save(&cfg);
                        if let Some(s) = &session {
                            s.shared.fps_cap.store(cfg.fps, Relaxed);
                        }
                    }
                    "quality" => {
                        cfg.quality = match parts.next() { Some("2") => 2, Some("3") => 3, _ => 1 };
                        settings::save(&cfg);
                        if let Some(s) = &session {
                            s.shared.quality.store(cfg.quality, Relaxed);
                            // A new picture size needs a new start of the stream: connect again to get it.
                            if s.shared.token.load(Relaxed) != 0 {
                                s.shared.rehello.store(true, Relaxed);
                            }
                        }
                    }
                    "forget" => {
                        cfg.forget(parts.next().unwrap_or(""));
                        settings::save(&cfg);
                        *probe::HOSTS.lock().unwrap() = cfg.macs.iter().map(|(h, _)| h.clone()).collect();
                    }
                    // Lock, restart or power off the Mac (the launcher asks twice before the last two).
                    "power" => {
                        let n = match parts.next() { Some("lock") => 1, Some("restart") => 2, Some("off") => 3, _ => 0 };
                        if n != 0 && session.as_ref().is_some_and(|s| s.shared.token.load(Relaxed) != 0) {
                            shared::log(&format!("asked the Mac to {}", ["", "lock", "restart", "power off"][n as usize]));
                            ui::send_script(vec![(5, n, 0)]);
                        }
                    }
                    // The Mac account's login password, kept for the Unlock button. Never logged.
                    "savelogin" => {
                        if !current_host.is_empty() {
                            cfg.set_login(&current_host, parts.next());
                            settings::save(&cfg);
                            last_push.clear();
                        }
                    }
                    "forgetlogin" => {
                        cfg.set_login(&current_host, None);
                        settings::save(&cfg);
                        last_push.clear();
                    }
                    // Wakes the Mac's screen, types the saved login password and presses Return.
                    "unlock" => {
                        if let (Some(pw), true) = (cfg.login_for(&current_host), session.as_ref().is_some_and(|s| s.shared.token.load(Relaxed) != 0)) {
                            let mut steps = vec![(5u8, 4, 0), (0, 900, 0)];
                            steps.extend(pw.chars().map(|c| (4u8, c as i32, 0)));
                            steps.extend([(0, 150, 0), (2, 0x0D, 1), (2, 0x0D, 0)]);
                            ui::send_script(steps);
                            shared::log("typed the saved Mac login");
                        }
                    }
                    "fullscreen" => ui::fullscreen(),
                    "sendfile" => {
                        if let (Some(s), Some(path)) = (&session, pick_file(&window)) {
                            files::send(&s.shared, path);
                        }
                    }
                    "connect" => {
                        let host = parts.next().unwrap_or("").trim().to_string();
                        let typed = parts.next().unwrap_or("").to_string();
                        // An empty password box means "use the saved one".
                        let password = if typed.is_empty() { cfg.password_for(&host).unwrap_or("").to_string() } else { typed };
                        end_session(&mut session);
                        failed = false;
                        was_connected = false;
                        message.clear();
                        match start_session(&host, &password, cfg.overlay, cfg.fps, cfg.quality) {
                            Ok(s) => {
                                current_host = host.clone();
                                pending = Some((host, password));
                                session = Some(s);
                            }
                            Err(e) => {
                                failed = true;
                                message = e;
                            }
                        }
                    }
                    "disconnect" => {
                        end_session(&mut session);
                        failed = false;
                        message.clear();
                    }
                    _ => {}
                }
            }
            Event::WindowEvent { event: WindowEvent::CloseRequested, .. } => window.set_visible(false),
            Event::NewEvents(StartCause::ResumeTimeReached { .. }) | Event::NewEvents(StartCause::Init) => {}
            _ => return,
        }

        // Tray clicks and menu choices.
        while let Ok(ev) = MenuEvent::receiver().try_recv() {
            if ev.id == *open_item.id() {
                show_window(&window);
            } else if ev.id == *quit_item.id() {
                end_session(&mut session);
                *control_flow = ControlFlow::Exit;
                return;
            }
        }
        while let Ok(ev) = TrayIconEvent::receiver().try_recv() {
            if let TrayIconEvent::Click { button: MouseButton::Left, button_state: MouseButtonState::Up, .. } = ev {
                show_window(&window);
            }
        }

        // Work out what the launcher should say.
        let mut phase = if failed { "failed" } else { "off" };
        let mut live = shared::Live::default();
        let (mut w, mut h) = (0, 0);
        let mut codec = "";
        let mut files_ready = false;
        let mut end: Option<(bool, String)> = None;
        if let Some(s) = session.as_mut() {
            let connected = s.shared.token.load(Relaxed) != 0;
            if let Some(err) = s.shared.fatal.lock().unwrap().take() {
                end = Some((true, err));
            } else if s.shared.quit.load(Relaxed) {
                end = Some((false, String::new())); // the Mac-screen window was closed
            } else if connected {
                if !s.shown {
                    s.shown = true;
                    was_connected = true;
                    ui::show(s.hwnd);
                    // The address and password worked: remember this Mac for one-click connect.
                    if let Some((host, password)) = pending.take() {
                        cfg.remember(&host, &password);
                        settings::save(&cfg);
                        let saved: Vec<String> = cfg.macs.iter().map(|(h, _)| js_string(h)).collect();
                        let _ = webview.evaluate_script(&format!("setSaved([{}])", saved.join(",")));
                        *probe::HOSTS.lock().unwrap() = cfg.macs.iter().map(|(h, _)| h.clone()).collect();
                    }
                }
                phase = "live";
                live = *s.shared.live.lock().unwrap();
                w = s.shared.width.load(Relaxed);
                h = s.shared.height.load(Relaxed);
                codec = if s.shared.codec.load(Relaxed) == 1 { "HEVC" } else { "H.264" };
                files_ready = s.shared.file_ready.load(Relaxed);
                message = s.shared.file_note.lock().unwrap().clone(); // last file sent or received
            } else if !was_connected && s.started.elapsed() > Duration::from_secs(6) {
                end = Some((true, String::new()));
            } else {
                phase = "connecting";
                if was_connected {
                    message = "The connection dropped. Trying again…".into();
                }
            }
        }
        if let Some((bad, text)) = end {
            end_session(&mut session);
            failed = bad;
            message = text;
            phase = if bad { "failed" } else { "off" };
        }
        probe::PAUSE.store(session.is_some(), Relaxed);
        let status: Vec<String> = probe::STATUS.lock().unwrap().iter().flatten().map(|(h, n)| format!("{}:{n}", js_string(h))).collect();
        let has_login = cfg.login_for(&current_host).is_some();
        let ts = tailscale::STATUS.lock().unwrap().clone().unwrap_or_default();
        let ts_js = if ts.text.is_empty() { "null".to_string() } else { format!("{{text:{},state:'{}'}}", js_string(&ts.text), ts.state) };
        let push = format!(
            "update({{phase:'{phase}',fps:{:.0},mbps:{:.1},delay:{:.0},w:{w},h:{h},codec:'{codec}',files:{files_ready},ts:{ts_js},login:{has_login},status:{{{}}},message:{}}})",
            live.fps,
            live.mbps,
            live.delay_ms,
            {
                let mut s = status;
                s.sort();
                s.join(",")
            },
            js_string(&message)
        );
        if push != last_push {
            let _ = webview.evaluate_script(&push);
            last_push = push;
        }
    });
}
