//! File transfer between this PC and the Mac. It runs beside the picture on its own TCP connection
//! to the same address and port (so it goes over Tailscale whenever the picture does), encrypted
//! with keys made from the password and fresh random numbers for every connection.
//!
//! Wire: client sends 16 random bytes, host answers 16 random bytes; then frames
//! `u32 length | ciphertext | tag(16)` with a nonce that counts up from 0 in each direction.
//! First byte of a frame: 1 begin (u64 size, name), 2 data, 3 end, 4 abort, 5 hello,
//! 6 clipboard text (UTF-8, at most 1,000,000 bytes),
//! 7 copied files or a picture follow (u8: 1 files, 2 picture) as ordinary begin/data/end files,
//! 8 that was all of them: the Mac puts them on its clipboard.
//!
//! Clipboard: text copied on one computer is put on the other one's clipboard. Only text copied
//! while connected is shared, never what was on the clipboard before.
use crate::shared::*;
use chacha20poly1305::aead::{Aead, KeyInit};
use chacha20poly1305::{ChaCha20Poly1305, Key, Nonce};
use hkdf::Hkdf;
use sha2::Sha256;
use std::fs::File;
use std::io::{self, Read, Write};
use std::net::{Shutdown, SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::Arc;
use std::time::Duration;

const BEGIN: u8 = 1;
const DATA: u8 = 2;
const END: u8 = 3;
const ABORT: u8 = 4;
const HELLO: u8 = 5;
const CLIP: u8 = 6;
const CLIP_MAX: usize = 1_000_000;
const CLIP_SET: u8 = 7;
const CLIP_SET_END: u8 = 8;
/// Copied files above this total are not sent by copy and paste (the launcher's Send a file has no limit).
const CLIP_FILES_MAX: u64 = 300 << 20;

struct Cipher {
    c: ChaCha20Poly1305,
    n: u64,
}
impl Cipher {
    fn new(password: &str, info: &[u8], client: &[u8; 16], host: &[u8; 16]) -> Self {
        let hk = Hkdf::<Sha256>::new(Some(b"rdesk-v1"), password.as_bytes());
        let mut i = info.to_vec();
        i.extend_from_slice(client);
        i.extend_from_slice(host);
        let mut k = [0u8; 32];
        hk.expand(&i, &mut k).unwrap();
        Cipher { c: ChaCha20Poly1305::new(Key::from_slice(&k)), n: 0 }
    }
    fn nonce(&mut self) -> [u8; 12] {
        let mut n = [0u8; 12];
        n[4..].copy_from_slice(&self.n.to_le_bytes());
        self.n += 1;
        n
    }
    fn write(&mut self, s: &mut TcpStream, plain: &[u8]) -> io::Result<()> {
        let n = self.nonce();
        let ct = self.c.encrypt(Nonce::from_slice(&n), plain).map_err(|_| io::Error::other("seal"))?;
        s.write_all(&(ct.len() as u32).to_le_bytes())?;
        s.write_all(&ct)
    }
    fn read(&mut self, s: &mut TcpStream) -> io::Result<Vec<u8>> {
        let mut l = [0u8; 4];
        s.read_exact(&mut l)?;
        let len = u32::from_le_bytes(l) as usize;
        if !(16..=1 << 20).contains(&len) {
            return Err(io::Error::other("bad frame"));
        }
        let mut b = vec![0u8; len];
        s.read_exact(&mut b)?;
        let n = self.nonce();
        self.c.decrypt(Nonce::from_slice(&n), b.as_slice()).map_err(|_| io::Error::other("wrong password or damaged data"))
    }
}

fn note(shared: &Shared, text: String) {
    *shared.file_note.lock().unwrap() = text;
}

/// Queues a file for the Mac. Called from the launcher button and from a drop on the Mac's screen.
pub fn send(shared: &Shared, path: PathBuf) {
    if !shared.file_ready.load(Relaxed) {
        note(shared, "File transfer is not ready yet. Try again in a moment.".into());
        return;
    }
    if let Some(tx) = shared.file_tx.lock().unwrap().as_ref() {
        let _ = tx.send(path);
    }
}

fn downloads() -> PathBuf {
    let home = std::env::var_os("USERPROFILE").map(PathBuf::from).unwrap_or_else(|| ".".into());
    let d = home.join("Downloads");
    let _ = std::fs::create_dir_all(&d);
    d
}

/// A name that is free in the folder: "report.pdf", then "report (1).pdf", ...
fn free_name(dir: &Path, name: &str) -> PathBuf {
    let clean: String = name.chars().filter(|c| !matches!(c, '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|') && !c.is_control()).collect();
    let clean = if clean.trim().is_empty() { "file".to_string() } else { clean };
    let p = Path::new(&clean);
    let stem = p.file_stem().and_then(|s| s.to_str()).unwrap_or("file").to_string();
    let ext = p.extension().and_then(|s| s.to_str()).map(|e| format!(".{e}")).unwrap_or_default();
    let mut out = dir.join(&clean);
    let mut i = 1;
    while out.exists() {
        out = dir.join(format!("{stem} ({i}){ext}"));
        i += 1;
    }
    out
}

fn receive_loop(mut s: TcpStream, mut rx: Cipher, shared: Arc<Shared>, alive: Arc<AtomicBool>) {
    let mut file: Option<(File, PathBuf, u64, u64)> = None; // file, path, size, received
    while let Ok(f) = rx.read(&mut s) {
        match f.first().copied() {
            Some(BEGIN) if f.len() >= 9 => {
                let size = u64::from_le_bytes(f[1..9].try_into().unwrap());
                let name = String::from_utf8_lossy(&f[9..]).to_string();
                let path = free_name(&downloads(), &name);
                match File::create(&path) {
                    Ok(h) => file = Some((h, path, size, 0)),
                    Err(e) => note(&shared, format!("Could not save {name}: {e}")),
                }
            }
            Some(DATA) => {
                if let Some((h, path, size, got)) = file.as_mut() {
                    if h.write_all(&f[1..]).is_err() {
                        note(&shared, "Could not write the file (disk full?).".into());
                        file = None;
                        continue;
                    }
                    let before = *got * 100 / (*size).max(1);
                    *got += f.len() as u64 - 1;
                    let pct = *got * 100 / (*size).max(1);
                    if pct != before {
                        let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("file");
                        note(&shared, format!("Receiving {name} from the Mac… {pct}%"));
                    }
                }
            }
            Some(END) => {
                if let Some((_, path, _, _)) = file.take() {
                    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("file").to_string();
                    note(&shared, format!("Received {name} from the Mac. It is in your Downloads folder."));
                    log(&format!("file received: {}", path.display()));
                }
            }
            Some(CLIP) => {
                let text = String::from_utf8_lossy(&f[1..]).replace("\r\n", "\n");
                let seq = crate::clip::write(&text);
                shared.clip_from_mac.store(seq, Relaxed);
                *shared.clip_status.lock().unwrap() = format!("got {} characters from the Mac", text.chars().count());
                log(&format!("clipboard: text from the Mac ({} bytes)", text.len()));
            }
            Some(ABORT) => {
                if let Some((_, path, _, _)) = file.take() {
                    let _ = std::fs::remove_file(path);
                    note(&shared, "The Mac stopped sending the file.".into());
                }
            }
            _ => {}
        }
    }
    if let Some((_, path, _, _)) = file.take() {
        let _ = std::fs::remove_file(path); // half a file is worse than none
    }
    alive.store(false, Relaxed);
}

fn send_file(s: &mut TcpStream, tx: &mut Cipher, shared: &Shared, path: &Path) -> io::Result<()> {
    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("file").to_string();
    let meta = std::fs::metadata(path)?;
    if !meta.is_file() {
        note(shared, format!("{name} is a folder. Zip it first, then send the zip."));
        return Ok(());
    }
    let mut f = File::open(path)?;
    let size = meta.len();
    let mut head = vec![BEGIN];
    head.extend_from_slice(&size.to_le_bytes());
    head.extend_from_slice(name.as_bytes());
    tx.write(s, &head)?;
    let mut buf = vec![0u8; 60_001];
    buf[0] = DATA;
    let (mut sent, mut last) = (0u64, u64::MAX);
    loop {
        let n = f.read(&mut buf[1..])?;
        if n == 0 {
            break;
        }
        if shared.quit.load(Relaxed) {
            let _ = tx.write(s, &[ABORT]);
            return Err(io::Error::other("stopped"));
        }
        tx.write(s, &buf[..n + 1])?;
        sent += n as u64;
        let pct = sent * 100 / size.max(1);
        if pct != last {
            last = pct;
            note(shared, format!("Sending {name} to the Mac… {pct}%"));
        }
    }
    tx.write(s, &[END])?;
    note(shared, format!("Sent {name}. It is in the Mac's Downloads folder."));
    log(&format!("file sent: {} ({size} bytes)", path.display()));
    Ok(())
}

/// Copied files or a copied picture: sent to the Mac, which puts them on its clipboard.
fn send_copied(s: &mut TcpStream, tx: &mut Cipher, shared: &Shared, item: crate::clip::Item) -> io::Result<()> {
    use crate::clip::Item;
    let say = |t: String| {
        log(&format!("clipboard: {t}"));
        *shared.clip_status.lock().unwrap() = t;
        shared.clip_shown.store(now_us() + 6_000_000, Relaxed);
    };
    let (kind, paths, what) = match item {
        Item::Text(_) => return Ok(()),
        Item::Picture(bytes, ext) => {
            let p = std::env::temp_dir().join(format!("Copied picture.{ext}"));
            std::fs::write(&p, &bytes)?;
            (2u8, vec![p], "the picture".to_string())
        }
        Item::Files(all) => {
            let files: Vec<PathBuf> = all.iter().filter(|p| p.is_file()).cloned().collect();
            let folders = all.len() - files.len();
            if files.is_empty() {
                say("folders cannot be copied across; zip the folder and copy the zip".into());
                return Ok(());
            }
            let total: u64 = files.iter().filter_map(|p| std::fs::metadata(p).ok()).map(|m| m.len()).sum();
            if total > CLIP_FILES_MAX {
                say(format!("the copied files are {} MB, too large for copy and paste; use Send a file", total >> 20));
                return Ok(());
            }
            let n = files.len();
            let what = if n == 1 { "1 file".to_string() } else { format!("{n} files") };
            (1u8, files, if folders > 0 { format!("{what} (folders left out)") } else { what })
        }
    };
    shared.clip_sending.store(true, Relaxed);
    tx.write(s, &[CLIP_SET, kind])?;
    for p in &paths {
        send_file(s, tx, shared, p)?;
    }
    tx.write(s, &[CLIP_SET_END])?;
    shared.clip_sending.store(false, Relaxed);
    if kind == 2 {
        let _ = std::fs::remove_file(&paths[0]);
    }
    note(shared, format!("Copied {what} to the Mac. Paste there."));
    say(format!("{what} ready to paste on the Mac"));
    Ok(())
}

fn connect(addr: SocketAddr, password: &str) -> io::Result<(TcpStream, Cipher, Cipher)> {
    let mut s = TcpStream::connect_timeout(&addr, Duration::from_secs(5))?;
    s.set_nodelay(true)?;
    s.set_read_timeout(Some(Duration::from_secs(8)))?;
    let (mut mine, mut theirs) = ([0u8; 16], [0u8; 16]);
    getrandom::getrandom(&mut mine).map_err(|_| io::Error::other("random"))?;
    s.write_all(&mine)?;
    s.read_exact(&mut theirs)?;
    let mut tx = Cipher::new(password, b"file-c2h", &mine, &theirs);
    let mut rx = Cipher::new(password, b"file-h2c", &mine, &theirs);
    tx.write(&mut s, &[HELLO])?;
    if rx.read(&mut s)?.first() != Some(&HELLO) {
        return Err(io::Error::other("unexpected answer"));
    }
    s.set_read_timeout(None)?;
    Ok((s, tx, rx))
}

pub fn start(addr: SocketAddr, password: &str, shared: Arc<Shared>) {
    let (tx_files, rx_files) = mpsc::channel::<PathBuf>();
    *shared.file_tx.lock().unwrap() = Some(tx_files);
    let password = password.to_string();
    let _ = std::thread::Builder::new().name("files".into()).spawn(move || {
        while !shared.quit.load(Relaxed) {
            // Only once the picture is up: that proves the address and the password.
            if shared.token.load(Relaxed) == 0 {
                std::thread::sleep(Duration::from_millis(300));
                continue;
            }
            let (mut s, mut tx, rx) = match connect(addr, &password) {
                Ok(v) => v,
                Err(e) => {
                    log(&format!("file link: {e}"));
                    *shared.clip_status.lock().unwrap() = format!("no link to the Mac ({e})");
                    std::thread::sleep(Duration::from_secs(3));
                    continue;
                }
            };
            log("file link: ready");
            *shared.clip_status.lock().unwrap() = "ready".into();
            let alive = Arc::new(AtomicBool::new(true));
            if let Ok(reader) = s.try_clone() {
                let (sh, al) = (shared.clone(), alive.clone());
                let _ = std::thread::Builder::new().name("files-rx".into()).spawn(move || receive_loop(reader, rx, sh, al));
            } else {
                continue;
            }
            shared.file_ready.store(true, Relaxed);
            // What is on the clipboard now is shared only when the Mac's screen window next comes
            // to the front (you are about to paste there), not just because the link came up.
            let mut clip_seq = crate::clip::seq();
            let mut clip_sent = 0u32;
            while alive.load(Relaxed) && !shared.quit.load(Relaxed) {
                match rx_files.recv_timeout(Duration::from_millis(300)) {
                    Ok(path) => {
                        if let Err(e) = send_file(&mut s, &mut tx, &shared, &path) {
                            note(&shared, format!("Sending stopped: {e}"));
                            break;
                        }
                    }
                    Err(RecvTimeoutError::Timeout) => {}
                    Err(RecvTimeoutError::Disconnected) => return,
                }
                // Something new was copied on this PC: give it to the Mac.
                let n = crate::clip::seq();
                let push = shared.clip_push.swap(false, Relaxed);
                if (n != clip_seq || push) && n != clip_sent && n != shared.clip_from_mac.load(Relaxed) {
                    clip_seq = n;
                    clip_sent = n;
                    let item = crate::clip::read_item();
                    let text = match item {
                        Some(crate::clip::Item::Text(t)) => Some(t),
                        Some(other) => {
                            // Files and pictures can be large: they go only when the Mac's screen
                            // window comes to the front, which is when a paste there can follow.
                            if !push {
                                clip_sent = 0;
                                *shared.clip_status.lock().unwrap() = "copied files or picture wait until the Mac's screen is in front".into();
                            } else if let Err(e) = send_copied(&mut s, &mut tx, &shared, other) {
                                *shared.clip_status.lock().unwrap() = format!("sending stopped: {e}");
                                shared.clip_sending.store(false, Relaxed);
                                break;
                            }
                            None
                        }
                        None => {
                            *shared.clip_status.lock().unwrap() = "the copied item cannot be shared".into();
                            None
                        }
                    };
                    if let Some(text) = text {
                        if !text.is_empty() {
                            if text.len() > CLIP_MAX {
                                note(&shared, "The copied text is too long to share with the Mac.".into());
                            } else {
                                let mut frame = vec![CLIP];
                                frame.extend_from_slice(text.as_bytes());
                                if tx.write(&mut s, &frame).is_err() {
                                    break;
                                }
                                *shared.clip_status.lock().unwrap() = format!("sent {} characters to the Mac", text.chars().count());
                                log(&format!("clipboard: text to the Mac ({} bytes)", text.len()));
                            }
                        }
                    }
                }
            }
            shared.file_ready.store(false, Relaxed);
            *shared.clip_status.lock().unwrap() = "link to the Mac closed, reconnecting".into();
            let _ = s.shutdown(Shutdown::Both);
        }
        shared.file_ready.store(false, Relaxed);
    });
}
