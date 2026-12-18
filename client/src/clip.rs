//! The Windows clipboard: text both ways; copied files and pictures are read here for the Mac. Text is handed around with "\n" line ends; Windows gets "\r\n".
use windows::Win32::Foundation::{HANDLE, HGLOBAL};
use windows::Win32::System::DataExchange::*;
use windows::Win32::System::Memory::*;

const CF_UNICODETEXT: u32 = 13;
const CF_DIB: u32 = 8;
const CF_HDROP: u32 = 15;

/// What was copied on this PC.
pub enum Item {
    Text(String),
    /// Files and folders copied in File Explorer.
    Files(Vec<std::path::PathBuf>),
    /// A copied picture as a whole image file, with its file ending ("png" or "bmp").
    Picture(Vec<u8>, &'static str),
}

unsafe fn bytes_of(h: HANDLE) -> Option<Vec<u8>> {
    let g = HGLOBAL(h.0);
    let p = GlobalLock(g) as *const u8;
    if p.is_null() {
        return None;
    }
    let v = std::slice::from_raw_parts(p, GlobalSize(g)).to_vec();
    let _ = GlobalUnlock(g);
    Some(v)
}

/// A clipboard bitmap is a .bmp file without its 14-byte file header: put the header in front.
fn bmp_file(dib: &[u8]) -> Option<Vec<u8>> {
    if dib.len() < 40 {
        return None;
    }
    let u32_at = |o: usize| u32::from_le_bytes([dib[o], dib[o + 1], dib[o + 2], dib[o + 3]]) as usize;
    let (head, bits, compression, used) = (u32_at(0), u16::from_le_bytes([dib[14], dib[15]]) as usize, u32_at(16), u32_at(32));
    let palette = if bits <= 8 { (if used != 0 { used } else { 1 << bits }) * 4 } else { 0 };
    let masks = if head == 40 && compression == 3 { 12 } else { 0 };
    let offset = 14 + head + masks + palette;
    if offset > 14 + dib.len() {
        return None;
    }
    let mut out = Vec::with_capacity(14 + dib.len());
    out.extend_from_slice(b"BM");
    out.extend_from_slice(&((14 + dib.len()) as u32).to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&(offset as u32).to_le_bytes());
    out.extend_from_slice(dib);
    Some(out)
}

/// What is on the clipboard: copied files first, then text, then a picture.
pub fn read_item() -> Option<Item> {
    use windows::Win32::UI::Shell::{DragQueryFileW, HDROP};
    if !open() {
        return None;
    }
    let out = unsafe {
        (|| {
            if let Ok(h) = GetClipboardData(CF_HDROP) {
                let drop = HDROP(h.0);
                let mut files = Vec::new();
                for i in 0..DragQueryFileW(drop, u32::MAX, None) {
                    let mut buf = [0u16; 1024];
                    let len = DragQueryFileW(drop, i, Some(&mut buf)) as usize;
                    if len > 0 {
                        files.push(std::path::PathBuf::from(String::from_utf16_lossy(&buf[..len])));
                    }
                }
                if !files.is_empty() {
                    return Some(Item::Files(files));
                }
            }
            if let Ok(h) = GetClipboardData(CF_UNICODETEXT) {
                let b = bytes_of(h)?;
                let wide: Vec<u16> = b.chunks_exact(2).map(|c| u16::from_le_bytes([c[0], c[1]])).take_while(|&c| c != 0).collect();
                return Some(Item::Text(String::from_utf16_lossy(&wide).replace("\r\n", "\n")));
            }
            // Browsers and screenshot tools also offer the picture as a PNG, which is much smaller.
            let png = RegisterClipboardFormatW(windows::core::w!("PNG"));
            if png != 0 {
                if let Ok(h) = GetClipboardData(png) {
                    if let Some(b) = bytes_of(h) {
                        if b.starts_with(&[0x89, b'P', b'N', b'G']) {
                            return Some(Item::Picture(b, "png"));
                        }
                    }
                }
            }
            let h = GetClipboardData(CF_DIB).ok()?;
            bmp_file(&bytes_of(h)?).map(|b| Item::Picture(b, "bmp"))
        })()
    };
    unsafe {
        let _ = CloseClipboard();
    }
    out
}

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
