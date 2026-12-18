//! State shared between the window, network and video threads.
use std::io::Write;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicI64, AtomicIsize, AtomicU32, AtomicU64, AtomicU8};
use std::sync::{Mutex, OnceLock};
use std::time::Instant;

/// Counters for one reporting interval. Sums + counts, so averages are exact.
#[derive(Default, Clone)]
pub struct Acc {
    pub frames: u32,
    pub lost: u32,
    pub bytes: u64,
    pub rendered: u32,
    pub skipped: u32,
    pub decode_errors: u32,
    pub dec_us: u64,
    pub dec_n: u32,
    pub render_us: u64,
    pub render_n: u32,
    pub e2e_us: u64,
    pub e2e_n: u32,
    pub e2e_max: u64,
    pub net_us: u64,
    pub net_n: u32,
    pub cap_us: i64,
    pub enc_us: u64,
    pub host_n: u32,
}

pub fn avg(sum: u64, n: u32) -> f64 {
    if n == 0 { 0.0 } else { sum as f64 / n as f64 }
}

#[derive(Default)]
pub struct Counters {
    pub fb: Acc,  // since the last feedback packet
    pub sec: Acc, // since the last panel refresh
}
impl Counters {
    pub fn both(&mut self, f: impl Fn(&mut Acc)) {
        f(&mut self.fb);
        f(&mut self.sec);
    }
}

#[derive(Default)]
pub struct Shared {
    pub quit: AtomicBool,
    pub token: AtomicU64,
    pub session: AtomicU32, // bumped on every (re)connect
    pub width: AtomicU32,
    pub height: AtomicU32,
    pub host_fps: AtomicU32,
    pub codec: AtomicU8,
    pub clock_offset: AtomicI64, // host clock - local clock, microseconds
    pub rtt_us: AtomicU32,
    pub waiting_key: AtomicBool,
    pub queue_depth: AtomicI32,
    pub last_packet_us: AtomicU64,
    pub client_w: AtomicU32,
    pub client_h: AtomicU32,
    pub resized: AtomicBool,
    pub redraw: AtomicBool,
    pub dest: Mutex<(i32, i32, i32, i32)>, // where the video sits in the window: left, top, right, bottom
    pub counters: Mutex<Counters>,
    pub panel: Mutex<String>,
    pub title: Mutex<String>,
    pub gpu: Mutex<String>,
    pub decoder: Mutex<String>,
    /// How the picture is stretched to the window (sharper scaling in use or not).
    pub scaler: Mutex<String>,
    pub renderer: Mutex<String>,
    pub fatal: Mutex<Option<String>>,
    pub main_hwnd: AtomicIsize,
    pub panel_on: AtomicBool,
    pub cursor: Mutex<Option<CursorShape>>,
    pub cursor_gen: AtomicU32,
    pub live: Mutex<Live>,
    /// File transfer: files waiting to go to the Mac, whether the link is up, and the last thing that happened.
    pub file_tx: Mutex<Option<std::sync::mpsc::Sender<std::path::PathBuf>>>,
    pub file_ready: AtomicBool,
    pub file_note: Mutex<String>,
    /// The last clipboard text that came from the Mac, so it is not sent straight back.
    /// The clipboard change number of text that came from the Mac (not to be sent back).
    pub clip_from_mac: AtomicU32,
    /// Set when the Mac's screen window comes to the front: share what is on the clipboard now.
    pub clip_push: AtomicBool,
    /// Copied files or a picture are on their way to the Mac (the window title shows the progress).
    pub clip_sending: AtomicBool,
    /// Until this time (now_us) the window title shows the last clipboard message.
    pub clip_shown: AtomicU64,
    /// File link and last clipboard event, for the diagnostics panel.
    pub clip_status: Mutex<String>,
    /// Frame rate asked of the Mac (0 = no limit).
    pub fps_cap: AtomicU32,
    /// Picture size asked of the Mac: 1 = 1280 × 720, 2 = 1600 × 900, 3 = 1920 × 1080.
    pub quality: AtomicU32,
    /// What this PC can decode, sent to the Mac when connecting. 0 = not known yet; otherwise
    /// 0x80 | bit 0 H.264 | bit 1 HEVC in hardware.
    pub caps: AtomicU32,
    /// Set by the video thread to connect again (after `caps` changed).
    pub rehello: AtomicBool,
}

/// The Mac's pointer picture, drawn locally so the pointer moves with no network delay.
#[derive(Clone)]
pub struct CursorShape {
    pub id: u32,
    pub bw: u32,
    pub bh: u32,
    pub hot_x: u32,
    pub hot_y: u32,
    pub lw: u32, // size on the Mac's screen, in video pixels
    pub lh: u32,
    pub rgba: Vec<u8>,
}

/// Last second's headline numbers, for the launcher window.
#[derive(Default, Clone, Copy)]
pub struct Live {
    pub fps: f64,
    pub mbps: f64,
    pub delay_ms: f64,
}

pub fn now_us() -> u64 {
    static BASE: OnceLock<Instant> = OnceLock::new();
    BASE.get_or_init(Instant::now).elapsed().as_micros() as u64
}

/// Diagnostic log: rdclient.log next to the .exe.
pub fn log(msg: &str) {
    static FILE: OnceLock<Mutex<Option<std::fs::File>>> = OnceLock::new();
    let f = FILE.get_or_init(|| {
        let path = std::env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(|d| d.join("rdclient.log")))
            .unwrap_or_else(|| "rdclient.log".into());
        Mutex::new(std::fs::OpenOptions::new().create(true).append(true).open(path).ok())
    });
    let t = unsafe { windows::Win32::System::SystemInformation::GetLocalTime() };
    if let Ok(mut g) = f.lock() {
        if let Some(file) = g.as_mut() {
            let _ = writeln!(
                file,
                "{:04}-{:02}-{:02} {:02}:{:02}:{:02}.{:03} {}",
                t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond, t.wMilliseconds, msg
            );
        }
    }
}
