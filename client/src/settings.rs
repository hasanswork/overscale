//! Remembered between runs: the Mac's address, the password, and whether the numbers panel is on.
//! The password is encrypted with Windows' own per-user protection (DPAPI): only this Windows
//! account on this PC can read it back.
use std::path::PathBuf;
use windows::Win32::Foundation::{LocalFree, HLOCAL};
use windows::Win32::Security::Cryptography::{CryptProtectData, CryptUnprotectData, CRYPT_INTEGER_BLOB};

#[derive(Default, Clone)]
pub struct Settings {
    /// The Mac used last.
    pub host: String,
    pub password: String,
    pub overlay: bool,
    /// Frame rate asked of the Mac: 60 or 30.
    pub fps: u32,
    /// Picture size asked of the Mac: 1 = 1280 × 720, 2 = 1600 × 900, 3 = 1920 × 1080.
    pub quality: u32,
    /// Saved Macs for one-click connect: (address, password), most recent first.
    pub macs: Vec<(String, String)>,
    /// The Mac account's own login password, for the Unlock button: (address, password).
    /// Saved only when asked, encrypted like the others.
    pub logins: Vec<(String, String)>,
}

impl Settings {
    pub fn password_for(&self, host: &str) -> Option<&str> {
        self.macs.iter().find(|(h, _)| h == host).map(|(_, p)| p.as_str())
    }
    /// Called after a connection worked: remember this Mac, most recent first.
    pub fn remember(&mut self, host: &str, password: &str) {
        self.macs.retain(|(h, _)| h != host);
        self.macs.insert(0, (host.to_string(), password.to_string()));
        self.macs.truncate(6);
        self.host = host.to_string();
        self.password = password.to_string();
    }
    pub fn login_for(&self, host: &str) -> Option<&str> {
        self.logins.iter().find(|(h, _)| h == host).map(|(_, p)| p.as_str())
    }
    pub fn set_login(&mut self, host: &str, password: Option<&str>) {
        self.logins.retain(|(h, _)| h != host);
        if let Some(p) = password.filter(|p| !p.is_empty()) {
            self.logins.push((host.to_string(), p.to_string()));
        }
    }
    pub fn forget(&mut self, host: &str) {
        self.logins.retain(|(h, _)| h != host);
        self.macs.retain(|(h, _)| h != host);
        if self.host == host {
            self.password.clear();
        }
    }
}

pub fn dir() -> PathBuf {
    let base = std::env::var_os("APPDATA").map(PathBuf::from).unwrap_or_else(|| ".".into());
    let d = base.join("Overscale");
    let _ = std::fs::create_dir_all(&d);
    // Settings saved under the app's earlier name carry over.
    let old = base.join("RemoteDesk").join("settings.txt");
    if !d.join("settings.txt").exists() && old.exists() {
        let _ = std::fs::copy(old, d.join("settings.txt"));
    }
    d
}

fn dpapi(data: &[u8], protect: bool) -> Option<Vec<u8>> {
    unsafe {
        let input = CRYPT_INTEGER_BLOB { cbData: data.len() as u32, pbData: data.as_ptr() as *mut u8 };
        let mut out = CRYPT_INTEGER_BLOB::default();
        let r = if protect {
            CryptProtectData(&input, None, None, None, None, 0, &mut out)
        } else {
            CryptUnprotectData(&input, None, None, None, None, 0, &mut out)
        };
        r.ok()?;
        let v = std::slice::from_raw_parts(out.pbData, out.cbData as usize).to_vec();
        let _ = LocalFree(Some(HLOCAL(out.pbData as *mut _)));
        Some(v)
    }
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}
fn unhex(s: &str) -> Option<Vec<u8>> {
    if s.len() % 2 != 0 {
        return None;
    }
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(s.get(i..i + 2)?, 16).ok()).collect()
}

fn unprotect(hexed: &str) -> Option<String> {
    unhex(hexed).and_then(|b| dpapi(&b, false)).and_then(|b| String::from_utf8(b).ok())
}
fn protect(text: &str) -> String {
    dpapi(text.as_bytes(), true).map(|b| hex(&b)).unwrap_or_default()
}

pub fn load() -> Settings {
    let mut s = Settings { fps: 60, quality: 1, ..Default::default() };
    let Ok(text) = std::fs::read_to_string(dir().join("settings.txt")) else { return s };
    for line in text.lines() {
        let Some((k, v)) = line.split_once('=') else { continue };
        match k {
            "host" => s.host = v.to_string(),
            "overlay" => s.overlay = v == "1",
            "fps" => s.fps = if v == "30" { 30 } else { 60 },
            "quality" => s.quality = match v { "2" => 2, "3" => 3, _ => 1 },
            "password" => s.password = unprotect(v).unwrap_or_default(),
            "login" => {
                if let Some((host, pass)) = v.split_once('\t') {
                    if let Some(p) = unprotect(pass) {
                        s.logins.push((host.to_string(), p));
                    }
                }
            }
            "mac" => {
                if let Some((host, pass)) = v.split_once('\t') {
                    if let Some(p) = unprotect(pass) {
                        s.macs.push((host.to_string(), p));
                    }
                }
            }
            _ => {}
        }
    }
    // Settings from before the saved list existed.
    if s.macs.is_empty() && !s.host.is_empty() && !s.password.is_empty() {
        s.macs.push((s.host.clone(), s.password.clone()));
    }
    s
}

pub fn save(s: &Settings) {
    let mut text = format!("host={}\noverlay={}\nfps={}\nquality={}\npassword={}\n", s.host, s.overlay as u8, s.fps, s.quality, protect(&s.password));
    for (host, pass) in &s.macs {
        text.push_str(&format!("mac={host}\t{}\n", protect(pass)));
    }
    for (host, pass) in &s.logins {
        text.push_str(&format!("login={host}\t{}\n", protect(pass)));
    }
    let _ = std::fs::write(dir().join("settings.txt"), text);
}
