//! UDP transport: handshake, clock sync, frame reassembly, feedback and input sending.
use crate::proto::*;
use crate::shared::*;
use crate::sysmon::SysMon;
use std::collections::{HashMap, VecDeque};
use std::net::{SocketAddr, UdpSocket};
use std::sync::atomic::Ordering::Relaxed;
use std::sync::mpsc::{Receiver, Sender};
use std::sync::Arc;
use std::time::Duration;

pub struct Frame {
    pub id: u32,
    pub pts: u64, // host display time, host clock, microseconds
    pub data: Vec<u8>,
}

pub enum InputMsg {
    Move(u16, u16),
    /// kind 1 button (a = 0 left / 1 right / 2 middle, b = down), 2 key (a = virtual key, b = down), 3 wheel (a = dx, b = dy)
    Event(u8, i32, i32),
    /// Events sent one after another with a short gap: kind 4 types a character (a = its code),
    /// kind 5 is a command for the Mac itself (a = 1 lock, 2 restart, 3 power off, 4 wake the screen),
    /// kind 0 waits a milliseconds. Used for the power buttons and for typing the Mac login.
    Script(Vec<(u8, i32, i32)>),
}

struct Partial {
    parts: Vec<Option<Vec<u8>>>,
    got: usize,
}

pub fn start(
    addr: SocketAddr,
    password: &str,
    shared: Arc<Shared>,
    frames: Sender<Frame>,
    input: Receiver<InputMsg>,
) -> std::io::Result<()> {
    let sock = UdpSocket::bind("0.0.0.0:0")?;
    sock.connect(addr)?;
    sock.set_read_timeout(Some(Duration::from_millis(200)))?;
    let sealer = Arc::new(Sealer::new(password));
    log(&format!("connecting to {addr}"));

    {
        let (sock, sealer, shared) = (sock.try_clone()?, sealer.clone(), shared.clone());
        std::thread::Builder::new().name("net-rx".into()).spawn(move || rx_loop(sock, sealer, shared, frames))?;
    }
    std::thread::Builder::new().name("net-tx".into()).spawn(move || tx_loop(sock, sealer, shared, input))?;
    Ok(())
}

fn rx_loop(sock: UdpSocket, sealer: Arc<Sealer>, shared: Arc<Shared>, frames: Sender<Frame>) {
    let mut buf = vec![0u8; 2048];
    let mut partial: HashMap<u32, Partial> = HashMap::new();
    let mut last_complete: u32 = 0;
    let mut best_rtt = u32::MAX;
    let mut session = 0u32;
    let mut cursor_parts: (u32, Vec<Option<Vec<u8>>>, usize) = (0, Vec::new(), 0);
    let mut cursor_session = 0u32;
    while !shared.quit.load(Relaxed) {
        let n = match sock.recv(&mut buf) {
            Ok(n) => n,
            Err(_) => continue,
        };
        let Some(plain) = sealer.open(&buf[..n]) else { continue };
        if plain.is_empty() {
            continue;
        }
        shared.last_packet_us.store(now_us(), Relaxed);
        let mut r = R::new(&plain);
        match r.u8() {
            HELLO_ACK => {
                let (_ver, _nonce, token) = (r.u16(), r.u64(), r.u64());
                let (w, h, fps, codec) = (r.u16(), r.u16(), r.u8(), r.u8());
                if !r.ok || token == shared.token.load(Relaxed) {
                    continue;
                }
                shared.width.store(w as u32, Relaxed);
                shared.height.store(h as u32, Relaxed);
                shared.host_fps.store(fps as u32, Relaxed);
                shared.codec.store(codec, Relaxed);
                shared.waiting_key.store(true, Relaxed);
                shared.session.fetch_add(1, Relaxed);
                shared.token.store(token, Relaxed);
                log(&format!("connected: {w}x{h} @{fps} fps, codec {}", if codec == 1 { "HEVC" } else { "H.264" }));
            }
            PONG => {
                let (cts, hts) = (r.u64(), r.u64());
                if !r.ok {
                    continue;
                }
                let now = now_us();
                let rtt = now.saturating_sub(cts).min(u32::MAX as u64) as u32;
                shared.rtt_us.store(rtt, Relaxed);
                // The lowest-delay sample gives the best clock offset estimate.
                if rtt <= best_rtt.saturating_add(best_rtt / 4) {
                    best_rtt = best_rtt.min(rtt);
                    shared.clock_offset.store(hts as i64 + (rtt / 2) as i64 - now as i64, Relaxed);
                }
            }
            VIDEO => {
                let (id, idx, total, flags) = (r.u32(), r.u16() as usize, r.u16() as usize, r.u8());
                let (pts, cap, enc) = (r.u64(), r.i32(), r.u32());
                if !r.ok || total == 0 || idx >= total {
                    continue;
                }
                let s = shared.session.load(Relaxed);
                if s != session {
                    session = s;
                    partial.clear();
                    last_complete = 0;
                    best_rtt = u32::MAX;
                }
                if last_complete != 0 && id <= last_complete {
                    continue;
                }
                let payload = r.rest();
                let p = partial.entry(id).or_insert_with(|| Partial { parts: vec![None; total], got: 0 });
                if p.parts.len() != total {
                    continue;
                }
                if p.parts[idx].is_none() {
                    p.parts[idx] = Some(payload.to_vec());
                    p.got += 1;
                }
                let bytes = payload.len() as u64;
                if p.got < total {
                    shared.counters.lock().unwrap().both(|a| a.bytes += bytes);
                    continue;
                }
                // Frame complete.
                let p = partial.remove(&id).unwrap();
                partial.retain(|k, _| *k > id);
                let key = flags & 1 != 0;
                let gap = if last_complete != 0 { id - last_complete - 1 } else { 0 };
                last_complete = id;
                if gap > 0 {
                    shared.waiting_key.store(true, Relaxed); // references are broken until a keyframe
                }
                let arrival = (now_us() as i64 + shared.clock_offset.load(Relaxed)) as u64;
                let sent_at = (pts as i64 + cap as i64 + enc as i64).max(0) as u64;
                let net = arrival.saturating_sub(sent_at);
                shared.counters.lock().unwrap().both(|a| {
                    a.bytes += bytes;
                    a.frames += 1;
                    a.lost += gap;
                    a.net_us += net;
                    a.net_n += 1;
                    a.cap_us += cap as i64;
                    a.enc_us += enc as u64;
                    a.host_n += 1;
                });
                if key {
                    shared.waiting_key.store(false, Relaxed);
                } else if shared.waiting_key.load(Relaxed) {
                    continue; // cannot be decoded without its reference
                }
                let mut data = Vec::with_capacity(total * 1200);
                for part in p.parts.into_iter().flatten() {
                    data.extend_from_slice(&part);
                }
                shared.queue_depth.fetch_add(1, Relaxed);
                if frames.send(Frame { id, pts, data }).is_err() {
                    return;
                }
            }
            CURSOR => {
                let (id, idx, total) = (r.u32(), r.u16() as usize, r.u16() as usize);
                let (bw, bh, hx, hy, lw, lh) = (r.u16(), r.u16(), r.u16(), r.u16(), r.u16(), r.u16());
                if !r.ok || total == 0 || idx >= total || total > 256 {
                    continue;
                }
                if shared.cursor.lock().unwrap().as_ref().map(|c| c.id) == Some(id) && cursor_session == shared.session.load(Relaxed) {
                    continue; // already have this picture
                }
                if cursor_parts.0 != id || cursor_parts.1.len() != total {
                    cursor_parts = (id, vec![None; total], 0);
                }
                if cursor_parts.1[idx].is_none() {
                    cursor_parts.1[idx] = Some(r.rest().to_vec());
                    cursor_parts.2 += 1;
                }
                if cursor_parts.2 == total {
                    let rgba: Vec<u8> = cursor_parts.1.drain(..).flatten().flatten().collect();
                    cursor_parts = (0, Vec::new(), 0);
                    if rgba.len() == bw as usize * bh as usize * 4 && bw > 0 && bh > 0 {
                        *shared.cursor.lock().unwrap() = Some(CursorShape {
                            id, bw: bw as u32, bh: bh as u32, hot_x: hx as u32, hot_y: hy as u32,
                            lw: lw as u32, lh: lh as u32, rgba,
                        });
                        cursor_session = shared.session.load(Relaxed);
                        shared.cursor_gen.fetch_add(1, Relaxed);
                        crate::ui::cursor_changed(shared.main_hwnd.load(Relaxed));
                    }
                }
            }
            _ => {}
        }
    }
}

fn tx_loop(sock: UdpSocket, sealer: Arc<Sealer>, shared: Arc<Shared>, input: Receiver<InputMsg>) {
    let send = |w: &W| {
        let _ = sock.send(&sealer.seal(&w.0));
    };
    let mut nonce_bytes = [0u8; 8];
    let _ = getrandom::getrandom(&mut nonce_bytes);
    let mut nonce = u64::from_le_bytes(nonce_bytes) | 1;
    let (mut last_hello, mut last_ping, mut last_fb, mut last_panel) = (0u64, 0u64, now_us(), now_us());
    let mut events: VecDeque<(u32, u8, i32, i32)> = VecDeque::new();
    let mut seq: u32 = 0;
    let mut resend = 0u32;
    let mut script: VecDeque<(u8, i32, i32)> = VecDeque::new();
    let mut script_at = 0u64;
    let mut pos: Option<(u16, u16)> = None;
    let mut last_fps10 = 0u16;
    let mut sysmon = SysMon::new();
    let mut log_tick = 0u32;

    while !shared.quit.load(Relaxed) {
        // Input events wake this loop at once; otherwise it ticks every 4 ms.
        let mut moved = false;
        let mut first = input.recv_timeout(Duration::from_millis(4)).ok();
        while let Some(m) = first.take().or_else(|| input.try_recv().ok()) {
            match m {
                InputMsg::Move(x, y) => {
                    pos = Some((x, y));
                    moved = true;
                }
                InputMsg::Event(kind, a, b) => {
                    seq += 1;
                    events.push_back((seq, kind, a, b));
                    while events.len() > 8 {
                        events.pop_front();
                    }
                    resend = 3; // sent now and in the next packets; the host applies each seq once
                }
                InputMsg::Script(steps) => script.extend(steps),
            }
        }
        let now = now_us();
        // One scripted step every 16 ms, so each goes out in several packets before the next.
        if shared.token.load(Relaxed) != 0 && now >= script_at {
            if let Some((kind, a, b)) = script.pop_front() {
                if kind == 0 {
                    script_at = now + a.max(0) as u64 * 1000;
                } else {
                    seq += 1;
                    events.push_back((seq, kind, a, b));
                    while events.len() > 8 {
                        events.pop_front();
                    }
                    resend = 3;
                    script_at = now + 16_000;
                }
            }
        }
        let token = shared.token.load(Relaxed);

        // The video thread found it cannot decode what the Mac sends: connect again with new abilities.
        if shared.rehello.swap(false, Relaxed) {
            shared.token.store(0, Relaxed);
            let _ = getrandom::getrandom(&mut nonce_bytes);
            nonce = u64::from_le_bytes(nonce_bytes) | 1;
            events.clear();
            continue;
        }
        if token == 0 {
            let caps = shared.caps.load(Relaxed);
            if caps != 0 && now - last_hello > 200_000 {
                last_hello = now;
                let mut w = W::default();
                w.u8(HELLO).u16(VERSION).u64(nonce).u8(caps as u8 & 0x7F).u8(shared.quality.load(Relaxed) as u8);
                // This PC's screen size: a Mac without a monitor gives its screen the same shape.
                let (sw, sh) = crate::ui::screen_size();
                w.u16(sw).u16(sh);
                send(&w);
            }
            continue;
        }
        // Host went silent (restarted or network gone): start a new session.
        if now.saturating_sub(shared.last_packet_us.load(Relaxed)) > 3_000_000 {
            log("no packets from the host for 3 s, reconnecting");
            shared.token.store(0, Relaxed);
            shared.last_packet_us.store(now, Relaxed);
            let _ = getrandom::getrandom(&mut nonce_bytes);
            nonce = u64::from_le_bytes(nonce_bytes) | 1;
            events.clear();
            continue;
        }

        if moved || resend > 0 {
            let (x, y) = if moved { pos.unwrap_or((0xFFFF, 0xFFFF)) } else { (0xFFFF, 0xFFFF) };
            let mut w = W::default();
            w.u8(INPUT).u64(token).u16(x).u16(y).u8(events.len() as u8);
            for (s, kind, a, b) in &events {
                w.u32(*s).u8(*kind).i32(*a).i32(*b);
            }
            send(&w);
            resend = resend.saturating_sub(1);
        }

        if now - last_ping > 250_000 {
            last_ping = now;
            let mut w = W::default();
            w.u8(PING).u64(token).u64(now).u8(shared.fps_cap.load(Relaxed) as u8).u8(shared.quality.load(Relaxed) as u8);
            send(&w);
        }

        let need_key = shared.waiting_key.load(Relaxed);
        if now - last_fb > 250_000 || (need_key && now - last_fb > 50_000) {
            let dt = (now - last_fb) as f64 / 1e6;
            last_fb = now;
            let a = std::mem::take(&mut shared.counters.lock().unwrap().fb);
            if dt > 0.2 {
                last_fps10 = (a.frames as f64 / dt * 10.0) as u16;
            }
            let mut w = W::default();
            w.u8(FEEDBACK).u64(token).u32(0);
            w.u16(a.frames.min(65535) as u16).u16(a.lost.min(65535) as u16);
            w.u8(need_key as u8).u8(shared.queue_depth.load(Relaxed).clamp(0, 255) as u8);
            w.u32(shared.rtt_us.load(Relaxed));
            w.u32(avg(a.dec_us, a.dec_n) as u32).u32(avg(a.render_us, a.render_n) as u32).u32(avg(a.e2e_us, a.e2e_n) as u32);
            w.u32((a.bytes as f64 * 8.0 / dt / 1000.0) as u32).u16(last_fps10);
            send(&w);
        }

        if now - last_panel >= 1_000_000 {
            let dt = (now - last_panel) as f64 / 1e6;
            last_panel = now;
            let a = std::mem::take(&mut shared.counters.lock().unwrap().sec);
            let sys = sysmon.sample();
            let (w, h) = (shared.width.load(Relaxed), shared.height.load(Relaxed));
            let loss = if a.frames + a.lost > 0 { a.lost as f64 / (a.frames + a.lost) as f64 * 100.0 } else { 0.0 };
            let host_n = a.host_n.max(1) as f64;
            let ms = |us: f64| us / 1000.0;
            let gpu = match (sys.gpu_app, sys.gpu_total) {
                (Some(app), Some(total)) => format!("{app:.0}% this app, {total:.0}% whole GPU"),
                _ => "not available".to_string(),
            };
            let text = format!(
                "Overscale diagnostics   (Ctrl+Alt+Shift+D hides this)\n\
                 Stream      {w}x{h}  {codec}   {mbps:.1} Mbps\n\
                 FPS         received {rfps:.0}   shown {sfps:.0}   skipped {skip}   lost {lost} ({loss:.1}%)\n\
                 Host        hand-over {cap:+.1} ms vs display time   encode {enc:.1} ms\n\
                 Network     {net:.1} ms one-way   RTT {rtt:.1} ms\n\
                 Decode      {dec:.1} ms   queue {q}   errors {derr}\n\
                 Render      {ren:.1} ms\n\
                 End to end  {e2e:.1} ms avg   {e2emax:.1} ms max   (host display time to Present)\n\
                 This PC     CPU {cpu:.0}%   memory {mem:.0} MB   GPU {gpu}\n\
                 Decoder     {decoder}\n\
                 Scaling     {scaler}\n\
                 Clipboard   {clip}\n\
                 Renderer    {renderer}\n\
                 GPU         {gpuname}",
                codec = if shared.codec.load(Relaxed) == 1 { "HEVC" } else { "H.264" },
                mbps = a.bytes as f64 * 8.0 / dt / 1e6,
                rfps = a.frames as f64 / dt,
                sfps = a.rendered as f64 / dt,
                skip = a.skipped,
                lost = a.lost,
                cap = ms(a.cap_us as f64 / host_n),
                enc = ms(a.enc_us as f64 / host_n),
                net = ms(avg(a.net_us, a.net_n)),
                rtt = ms(shared.rtt_us.load(Relaxed) as f64),
                dec = ms(avg(a.dec_us, a.dec_n)),
                q = shared.queue_depth.load(Relaxed),
                derr = a.decode_errors,
                ren = ms(avg(a.render_us, a.render_n)),
                e2e = ms(avg(a.e2e_us, a.e2e_n)),
                e2emax = ms(a.e2e_max as f64),
                cpu = sys.cpu,
                mem = sys.mem_mb,
                decoder = shared.decoder.lock().unwrap(),
                scaler = shared.scaler.lock().unwrap(),
                clip = shared.clip_status.lock().unwrap(),
                renderer = shared.renderer.lock().unwrap(),
                gpuname = shared.gpu.lock().unwrap(),
            );
            *shared.live.lock().unwrap() = Live {
                fps: a.rendered as f64 / dt,
                mbps: a.bytes as f64 * 8.0 / dt / 1e6,
                delay_ms: ms(avg(a.e2e_us, a.e2e_n)),
            };
            let copying = if shared.clip_sending.load(Relaxed) {
                format!("   |   {}", shared.file_note.lock().unwrap())
            } else if now_us() < shared.clip_shown.load(Relaxed) {
                format!("   |   Clipboard: {}", shared.clip_status.lock().unwrap())
            } else {
                String::new()
            };
            *shared.title.lock().unwrap() = format!(
                "Overscale  {w}x{h}  {:.0} fps  {:.1} ms{copying}",
                a.rendered as f64 / dt,
                ms(avg(a.e2e_us, a.e2e_n))
            );
            log_tick += 1;
            if log_tick % 10 == 0 {
                log(&text.replace('\n', " | "));
            }
            *shared.panel.lock().unwrap() = text;
        }
    }
    let token = shared.token.load(Relaxed);
    if token != 0 {
        let mut w = W::default();
        w.u8(BYE).u64(token);
        send(&w);
    }
}
