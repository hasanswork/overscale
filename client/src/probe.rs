//! Whether each saved Mac can be reached right now, for the launcher: a short TCP connection to
//! the port Overscale Host listens on, every few seconds while nothing is connected.
//! 2 = ready (Overscale Host is started), 1 = the Mac answers but Overscale Host is not started,
//! 0 = no answer (off, asleep, or not on this network or Tailscale).
use std::collections::HashMap;
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};
use std::sync::Mutex;
use std::time::Duration;

pub static HOSTS: Mutex<Vec<String>> = Mutex::new(Vec::new());
pub static STATUS: Mutex<Option<HashMap<String, u8>>> = Mutex::new(None);
/// Set while a session is up: the connection itself says the Mac is there.
pub static PAUSE: AtomicBool = AtomicBool::new(false);

fn check(host: &str) -> u8 {
    let target = if host.contains(':') { host.to_string() } else { format!("{host}:47800") };
    let Some(addr) = target.to_socket_addrs().ok().and_then(|mut a| a.next()) else { return 0 };
    match TcpStream::connect_timeout(&addr, Duration::from_millis(1500)) {
        Ok(_) => 2,
        Err(e) if e.kind() == std::io::ErrorKind::ConnectionRefused => 1,
        Err(_) => 0,
    }
}

pub fn start() {
    let _ = std::thread::Builder::new().name("probe".into()).spawn(|| loop {
        if !PAUSE.load(Relaxed) {
            let hosts = HOSTS.lock().unwrap().clone();
            let now: HashMap<String, u8> = hosts.iter().map(|h| (h.clone(), check(h))).collect();
            *STATUS.lock().unwrap() = Some(now);
        }
        // Checked sooner right after the list changes or a session ends.
        for _ in 0..10 {
            std::thread::sleep(Duration::from_millis(500));
            if HOSTS.lock().unwrap().iter().any(|h| !STATUS.lock().unwrap().as_ref().is_some_and(|s| s.contains_key(h))) {
                break;
            }
        }
    });
}
