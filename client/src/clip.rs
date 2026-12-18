//! The Windows clipboard, text only. Text is handed around with "\n" line ends; Windows gets "\r\n".
use windows::Win32::Foundation::{HANDLE, HGLOBAL};
use windows::Win32::System::DataExchange::*;
use windows::Win32::System::Memory::*;

const CF_UNICODETEXT: u32 = 13;

/// Changes every time anything is copied on this PC.
pub fn seq() -> u32 {
    unsafe { GetClipboardSequenceNumber() }
}

fn open() -> bool {
    // Another program may hold the clipboard for a moment.
    for _ in 0..10 {
        if unsafe { OpenClipboard(None) }.is_ok() {
            return true;
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    false
}

/// The text on the clipboard, if it holds text.
pub fn read() -> Option<String> {
    if !open() {
        return None;
    }
    let out = unsafe {
        (|| {
            let h = GetClipboardData(CF_UNICODETEXT).ok()?;
            let g = HGLOBAL(h.0);
            let p = GlobalLock(g) as *const u16;
            if p.is_null() {
                return None;
            }
            let max = GlobalSize(g) / 2;
            let mut n = 0;
            while n < max && *p.add(n) != 0 {
                n += 1;
            }
            let s = String::from_utf16_lossy(std::slice::from_raw_parts(p, n));
            let _ = GlobalUnlock(g);
            Some(s.replace("\r\n", "\n"))
        })()
    };
    unsafe {
        let _ = CloseClipboard();
    }
    out
}

/// Puts text on the clipboard. Returns the clipboard's change number afterwards.
pub fn write(text: &str) -> u32 {
    let wide: Vec<u16> = text.replace("\r\n", "\n").replace('\n', "\r\n").encode_utf16().chain(std::iter::once(0)).collect();
    if !open() {
        return seq();
    }
    unsafe {
        let _ = EmptyClipboard();
        if let Ok(g) = GlobalAlloc(GMEM_MOVEABLE, wide.len() * 2) {
            let p = GlobalLock(g) as *mut u16;
            if !p.is_null() {
                std::ptr::copy_nonoverlapping(wide.as_ptr(), p, wide.len());
                let _ = GlobalUnlock(g);
                // On success Windows owns the memory.
                let _ = SetClipboardData(CF_UNICODETEXT, Some(HANDLE(g.0)));
            }
        }
        let _ = CloseClipboard();
    }
    seq()
}
