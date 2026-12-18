//! Setup, uninstall and "start with Windows". The setup program is this same .exe under a name that
//! contains "setup": it copies itself into the user's programs folder as Overscale.exe. Everything
//! is per user, so no administrator prompt is needed.
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};
use tao::dpi::LogicalSize;
use tao::event::{Event, WindowEvent};
use tao::event_loop::{ControlFlow, EventLoopBuilder};
use tao::platform::windows::WindowBuilderExtWindows;
use tao::window::WindowBuilder;
use windows::core::{Interface, PCWSTR};
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, IPersistFile, CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED};
use windows::Win32::UI::Shell::{FOLDERID_Desktop, IShellLinkW, SHGetKnownFolderPath, ShellLink, KF_FLAG_DEFAULT};
use windows::Win32::UI::WindowsAndMessaging::{MessageBoxW, IDYES, MB_ICONINFORMATION, MB_ICONQUESTION, MB_OK, MB_YESNO};
use wry::{WebContext, WebViewBuilder};

const NO_WINDOW: u32 = 0x0800_0000;
const APP: &str = "Overscale";
const RUN_KEY: &str = r"HKCU\Software\Microsoft\Windows\CurrentVersion\Run";
const UNINSTALL_KEY: &str = r"HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\Overscale";
const SETUP_HTML: &str = include_str!("setup.html");

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}
fn reg(args: &[&str]) -> bool {
    Command::new("reg").args(args).creation_flags(NO_WINDOW).status().map(|s| s.success()).unwrap_or(false)
}
fn env_dir(name: &str) -> PathBuf {
    std::env::var_os(name).map(PathBuf::from).unwrap_or_else(|| ".".into())
}

pub fn install_dir() -> PathBuf {
    env_dir("LOCALAPPDATA").join("Programs").join(APP)
}
fn installed_exe() -> PathBuf {
    install_dir().join("Overscale.exe")
}
fn start_menu_link() -> PathBuf {
    env_dir("APPDATA").join(r"Microsoft\Windows\Start Menu\Programs").join("Overscale.lnk")
}
fn desktop_link() -> PathBuf {
    let dir = unsafe {
        SHGetKnownFolderPath(&FOLDERID_Desktop, KF_FLAG_DEFAULT, None).ok().and_then(|p| p.to_string().ok()).map(PathBuf::from)
    };
    dir.unwrap_or_else(|| env_dir("USERPROFILE").join("Desktop")).join("Overscale.lnk")
}

/// True when the name of this .exe says it is the setup program.
pub fn is_setup() -> bool {
    std::env::current_exe()
        .ok()
        .and_then(|p| p.file_stem().map(|s| s.to_string_lossy().to_lowercase()))
        .is_some_and(|n| n.contains("setup") || n.contains("install"))
}

pub fn autostart() -> bool {
    reg(&["query", RUN_KEY, "/v", APP])
}

/// On: Windows opens Overscale (quietly, in the tray) when you sign in.
pub fn set_autostart(on: bool) {
    if on {
        let exe = std::env::current_exe().unwrap_or_else(|_| installed_exe());
        let value = format!("\"{}\" --startup", exe.display());
        reg(&["add", RUN_KEY, "/v", APP, "/t", "REG_SZ", "/d", &value, "/f"]);
    } else {
        reg(&["delete", RUN_KEY, "/v", APP, "/f"]);
    }
}

fn shortcut(link: &Path, target: &Path) -> windows::core::Result<()> {
    unsafe {
        let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
        let sl: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)?;
        let t = wide(&target.to_string_lossy());
        sl.SetPath(PCWSTR(t.as_ptr()))?;
        sl.SetIconLocation(PCWSTR(t.as_ptr()), 0)?;
        if let Some(dir) = target.parent() {
            sl.SetWorkingDirectory(PCWSTR(wide(&dir.to_string_lossy()).as_ptr()))?;
        }
        sl.SetDescription(PCWSTR(wide("Control your Mac from this PC").as_ptr()))?;
        let file: IPersistFile = sl.cast()?;
        file.Save(PCWSTR(wide(&link.to_string_lossy()).as_ptr()), true)?;
    }
    Ok(())
}

fn install(desktop: bool, autostart: bool) -> Result<(), String> {
    let me = std::env::current_exe().map_err(|e| e.to_string())?;
    let dir = install_dir();
    std::fs::create_dir_all(&dir).map_err(|e| format!("Could not create {}: {e}", dir.display()))?;
    let target = installed_exe();
    if me != target {
        // An older copy may be running (also in the tray): close it so the file can be replaced.
        let _ = Command::new("taskkill").args(["/IM", "Overscale.exe", "/F"]).creation_flags(NO_WINDOW).status();
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            match std::fs::copy(&me, &target) {
                Ok(_) => break,
                Err(e) if Instant::now() > deadline => return Err(format!("Could not copy the app: {e}")),
                Err(_) => std::thread::sleep(Duration::from_millis(250)),
            }
        }
    }
    shortcut(&start_menu_link(), &target).map_err(|e| format!("Could not make the Start menu shortcut: {e}"))?;
    if desktop {
        shortcut(&desktop_link(), &target).map_err(|e| format!("Could not make the desktop shortcut: {e}"))?;
    }
    let exe = target.to_string_lossy().to_string();
    let uninstall = format!("\"{exe}\" --uninstall");
    let size_kb = std::fs::metadata(&target).map(|m| m.len() / 1024).unwrap_or(0).to_string();
    for (name, kind, value) in [
        ("DisplayName", "REG_SZ", APP),
        ("DisplayVersion", "REG_SZ", "1.0"),
        ("Publisher", "REG_SZ", APP),
        ("DisplayIcon", "REG_SZ", exe.as_str()),
        ("InstallLocation", "REG_SZ", dir.to_string_lossy().as_ref()),
        ("UninstallString", "REG_SZ", uninstall.as_str()),
        ("NoModify", "REG_DWORD", "1"),
        ("NoRepair", "REG_DWORD", "1"),
        ("EstimatedSize", "REG_DWORD", size_kb.as_str()),
    ] {
        reg(&["add", UNINSTALL_KEY, "/v", name, "/t", kind, "/d", value, "/f"]);
    }
    let value = format!("\"{exe}\" --startup");
    if autostart {
        reg(&["add", RUN_KEY, "/v", APP, "/t", "REG_SZ", "/d", &value, "/f"]);
    } else {
        reg(&["delete", RUN_KEY, "/v", APP, "/f"]);
    }
    crate::shared::log(&format!("installed to {}", dir.display()));
    Ok(())
}

/// "Uninstall" in Windows Settings runs the installed app with --uninstall.
pub fn uninstall() {
    let ask = wide("Remove Overscale from this PC?\n\nThe saved Mac address and password are removed too.");
    let title = wide(APP);
    let answer = unsafe { MessageBoxW(None, PCWSTR(ask.as_ptr()), PCWSTR(title.as_ptr()), MB_YESNO | MB_ICONQUESTION) };
    if answer != IDYES {
        return;
    }
    let me = std::process::id().to_string();
    let _ = Command::new("taskkill")
        .args(["/IM", "Overscale.exe", "/F", "/FI", &format!("PID ne {me}")])
        .creation_flags(NO_WINDOW)
        .status();
    let _ = std::fs::remove_file(start_menu_link());
    let _ = std::fs::remove_file(desktop_link());
    reg(&["delete", RUN_KEY, "/v", APP, "/f"]);
    reg(&["delete", UNINSTALL_KEY, "/f"]);
    let _ = std::fs::remove_dir_all(env_dir("APPDATA").join(APP));
    let done = wide("Overscale has been removed.");
    unsafe {
        MessageBoxW(None, PCWSTR(done.as_ptr()), PCWSTR(title.as_ptr()), MB_OK | MB_ICONINFORMATION);
    }
    // A running program cannot delete its own file: a small command does it a moment after we exit.
    let dir = install_dir();
    if std::env::current_exe().is_ok_and(|p| p.starts_with(&dir)) {
        let script = format!("ping -n 3 127.0.0.1 >nul & rmdir /s /q \"{}\"", dir.display());
        let _ = Command::new("cmd").args(["/C", &script]).current_dir(env_dir("TEMP")).creation_flags(NO_WINDOW).spawn();
    }
}

/// The setup window.
pub fn run_setup() {
    let event_loop = EventLoopBuilder::<String>::with_user_event().build();
    let proxy = event_loop.create_proxy();
    let window = WindowBuilder::new()
        .with_title("Overscale Setup")
        .with_decorations(false)
        .with_undecorated_shadow(true)
        .with_resizable(false)
        .with_inner_size(LogicalSize::new(560.0, 440.0))
        .with_window_icon(crate::icon())
        .build(&event_loop)
        .expect("window");
    crate::round_corners(&window);
    let mut context = WebContext::new(Some(env_dir("TEMP").join("OverscaleSetup")));
    let webview = match WebViewBuilder::new_with_web_context(&mut context)
        .with_html(SETUP_HTML)
        .with_ipc_handler(move |req| {
            let _ = proxy.send_event(req.body().clone());
        })
        .build(&window)
    {
        Ok(w) => w,
        Err(_) => {
            // No WebView2 on this PC: install without the window.
            match install(true, false) {
                Ok(()) => {
                    let _ = Command::new(installed_exe()).spawn();
                }
                Err(e) => crate::ui::message_box(&e),
            }
            return;
        }
    };
    event_loop.run(move |event, _, control_flow| {
        *control_flow = ControlFlow::Wait;
        match event {
            Event::UserEvent(msg) => {
                let mut parts = msg.split('\n');
                match parts.next().unwrap_or("") {
                    "drag" => {
                        let _ = window.drag_window();
                    }
                    "min" => window.set_minimized(true),
                    "close" => *control_flow = ControlFlow::Exit,
                    "install" => {
                        let desktop = parts.next() == Some("1");
                        let auto = parts.next() == Some("1");
                        let script = match install(desktop, auto) {
                            Ok(()) => "done()".to_string(),
                            Err(e) => format!("fail({})", crate::js_string(&e)),
                        };
                        let _ = webview.evaluate_script(&script);
                    }
                    "open" => {
                        let _ = Command::new(installed_exe()).current_dir(install_dir()).spawn();
                        *control_flow = ControlFlow::Exit;
                    }
                    _ => {}
                }
            }
            Event::WindowEvent { event: WindowEvent::CloseRequested, .. } => *control_flow = ControlFlow::Exit,
            _ => {}
        }
    });
}
