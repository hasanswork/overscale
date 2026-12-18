//! Tailscale status for the launcher: is Tailscale on here, and is the link to the Mac direct or relayed.
use std::net::{Ipv4Addr, UdpSocket};
use std::os::windows::process::CommandExt;
use std::process::Command;
use std::sync::Mutex;

#[derive(Clone, Default)]
pub struct Status {
    pub text: String,
    pub state: &'static str, // "on", "off", "warn"
}

/// The Mac address of the open session ("" when there is none). Set by the launcher.
pub static TARGET: Mutex<String> = Mutex::new(String::new());
pub static STATUS: Mutex<Option<Status>> = Mutex::new(None);

fn is_tailscale(ip: Ipv4Addr) -> bool {
    let o = ip.octets();
    o[0] == 100 && (o[1] & 0xC0) == 64
}

/// This PC's Tailscale address, found without sending anything: ask Windows which address it
/// would use to reach Tailscale's own service address.
fn local_ip() -> Option<Ipv4Addr> {
    let s = UdpSocket::bind("0.0.0.0:0").ok()?;
    s.connect("100.100.100.100:53").ok()?;
    match s.local_addr().ok()?.ip() {
        std::net::IpAddr::V4(ip) if is_tailscale(ip) => Some(ip),
        _ => None,
    }
}

fn cli_status() -> Option<serde_json::Value> {
    for exe in ["tailscale", r"C:\Program Files\Tailscale\tailscale.exe"] {
        if let Ok(out) = Command::new(exe).args(["status", "--json"]).creation_flags(0x0800_0000).output() {
            if let Ok(v) = serde_json::from_slice(&out.stdout) {
                return Some(v);
            }
        }
    }
    None
}

fn check() -> Status {
    let target = TARGET.lock().unwrap().clone();
    let target_ip: Option<Ipv4Addr> = target.split(':').next().and_then(|h| h.parse().ok());
    let json = cli_status();
    let running = json.as_ref().and_then(|j| j["BackendState"].as_str()).map(|s| s == "Running");
    let on = running.unwrap_or_else(|| local_ip().is_some());
    if !on {
        return Status { text: "Tailscale off".into(), state: "off" };
    }
    let Some(ip) = target_ip.filter(|ip| is_tailscale(*ip)) else {
        let text = if target.is_empty() { "Tailscale on" } else { "Tailscale on · not used for this Mac" };
        return Status { text: text.into(), state: "on" };
    };
    let peer = json.as_ref().and_then(|j| j["Peer"].as_object()).and_then(|peers| {
        peers.values().find(|p| p["TailscaleIPs"].as_array().is_some_and(|a| a.iter().any(|x| x.as_str() == Some(&ip.to_string()))))
    });
    let Some(p) = peer else {
        return Status { text: "Tailscale on".into(), state: "on" };
    };
    if p["Online"].as_bool() == Some(false) {
        return Status { text: "Tailscale · Mac is offline".into(), state: "warn" };
    }
    if !p["CurAddr"].as_str().unwrap_or("").is_empty() {
        return Status { text: "Tailscale · direct".into(), state: "on" };
    }
    match p["Relay"].as_str().filter(|r| !r.is_empty()) {
        Some(r) => Status { text: format!("Tailscale · relayed ({r})"), state: "warn" },
        None => Status { text: "Tailscale on".into(), state: "on" },
    }
}

pub fn start() {
    let _ = std::thread::Builder::new().name("tailscale".into()).spawn(|| loop {
        let s = check();
        *STATUS.lock().unwrap() = Some(s);
        std::thread::sleep(std::time::Duration::from_secs(4));
    });
}
