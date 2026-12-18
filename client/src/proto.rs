//! Wire protocol v1 (see README.md). All integers little-endian.
use chacha20poly1305::aead::{Aead, KeyInit};
use chacha20poly1305::{ChaCha20Poly1305, Key, Nonce};
use hkdf::Hkdf;
use sha2::Sha256;
use std::sync::atomic::{AtomicU64, Ordering};

pub const HELLO: u8 = 1;
pub const HELLO_ACK: u8 = 2;
pub const VIDEO: u8 = 3;
pub const INPUT: u8 = 4;
pub const PING: u8 = 5;
pub const PONG: u8 = 6;
pub const FEEDBACK: u8 = 7;
pub const BYE: u8 = 8;
pub const CURSOR: u8 = 9;
pub const VERSION: u16 = 2;

/// ChaCha20-Poly1305 on every datagram: nonce(12) | ciphertext | tag(16).
pub struct Sealer {
    tx: ChaCha20Poly1305,
    rx: ChaCha20Poly1305,
    prefix: [u8; 4],
    counter: AtomicU64,
}

impl Sealer {
    pub fn new(password: &str) -> Self {
        let hk = Hkdf::<Sha256>::new(Some(b"rdesk-v1"), password.as_bytes());
        let mut c2h = [0u8; 32];
        let mut h2c = [0u8; 32];
        hk.expand(b"c2h", &mut c2h).unwrap();
        hk.expand(b"h2c", &mut h2c).unwrap();
        let mut prefix = [0u8; 4];
        let _ = getrandom::getrandom(&mut prefix);
        Sealer {
            tx: ChaCha20Poly1305::new(Key::from_slice(&c2h)),
            rx: ChaCha20Poly1305::new(Key::from_slice(&h2c)),
            prefix,
            counter: AtomicU64::new(0),
        }
    }

    pub fn seal(&self, plain: &[u8]) -> Vec<u8> {
        let c = self.counter.fetch_add(1, Ordering::Relaxed) + 1;
        let mut n = [0u8; 12];
        n[..4].copy_from_slice(&self.prefix);
        n[4..].copy_from_slice(&c.to_le_bytes());
        let ct = self.tx.encrypt(Nonce::from_slice(&n), plain).expect("encrypt");
        let mut out = Vec::with_capacity(12 + ct.len());
        out.extend_from_slice(&n);
        out.extend_from_slice(&ct);
        out
    }

    pub fn open(&self, pkt: &[u8]) -> Option<Vec<u8>> {
        if pkt.len() < 28 {
            return None;
        }
        self.rx.decrypt(Nonce::from_slice(&pkt[..12]), &pkt[12..]).ok()
    }
}

#[derive(Default)]
pub struct W(pub Vec<u8>);
impl W {
    pub fn u8(&mut self, v: u8) -> &mut Self { self.0.push(v); self }
    pub fn u16(&mut self, v: u16) -> &mut Self { self.0.extend_from_slice(&v.to_le_bytes()); self }
    pub fn u32(&mut self, v: u32) -> &mut Self { self.0.extend_from_slice(&v.to_le_bytes()); self }
    pub fn u64(&mut self, v: u64) -> &mut Self { self.0.extend_from_slice(&v.to_le_bytes()); self }
    pub fn i32(&mut self, v: i32) -> &mut Self { self.0.extend_from_slice(&v.to_le_bytes()); self }
}

pub struct R<'a> {
    b: &'a [u8],
    pub o: usize,
    pub ok: bool,
}
impl<'a> R<'a> {
    pub fn new(b: &'a [u8]) -> Self { R { b, o: 0, ok: true } }
    fn take<const N: usize>(&mut self) -> [u8; N] {
        let mut out = [0u8; N];
        if self.o + N <= self.b.len() {
            out.copy_from_slice(&self.b[self.o..self.o + N]);
            self.o += N;
        } else {
            self.ok = false;
        }
        out
    }
    pub fn u8(&mut self) -> u8 { self.take::<1>()[0] }
    pub fn u16(&mut self) -> u16 { u16::from_le_bytes(self.take()) }
    pub fn u32(&mut self) -> u32 { u32::from_le_bytes(self.take()) }
    pub fn u64(&mut self) -> u64 { u64::from_le_bytes(self.take()) }
    pub fn i32(&mut self) -> i32 { i32::from_le_bytes(self.take()) }
    pub fn rest(&self) -> &'a [u8] { &self.b[self.o.min(self.b.len())..] }
}
