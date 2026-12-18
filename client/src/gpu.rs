//! GPU and driver detection: vendor, model, driver version, hardware decode profiles.
//! Read-only: nothing here installs or changes a driver.
use crate::shared::log;
use windows::core::{Interface, GUID};
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::*;

pub struct GpuInfo {
    pub summary: String,
    pub h264: bool,
    pub hevc: bool,
}

fn vendor(id: u32) -> &'static str {
    match id {
        0x10DE => "NVIDIA",
        0x8086 => "Intel",
        0x1002 | 0x1022 => "AMD",
        0x1414 => "Microsoft (software)",
        0x5143 => "Qualcomm",
        _ => "Unknown vendor",
    }
}

fn utf16(s: &[u16]) -> String {
    let end = s.iter().position(|c| *c == 0).unwrap_or(s.len());
    String::from_utf16_lossy(&s[..end])
}

/// Lists every adapter in the log, then describes the one the device actually runs on.
pub unsafe fn detect(device: &ID3D11Device) -> GpuInfo {
    if let Ok(factory) = CreateDXGIFactory1::<IDXGIFactory1>() {
        let mut i = 0;
        while let Ok(a) = factory.EnumAdapters1(i) {
            if let Ok(d) = a.GetDesc1() {
                log(&format!(
                    "gpu: adapter {i}: {} [{} {:04X}:{:04X}] {} MB dedicated{}",
                    utf16(&d.Description),
                    vendor(d.VendorId),
                    d.VendorId,
                    d.DeviceId,
                    d.DedicatedVideoMemory / 1_048_576,
                    if d.Flags & DXGI_ADAPTER_FLAG_SOFTWARE.0 as u32 != 0 { " (software)" } else { "" }
                ));
            }
            i += 1;
        }
    }

    let mut name = "unknown GPU".to_string();
    let mut driver = "unknown".to_string();
    let mut vend = "";
    if let Ok(adapter) = device.cast::<IDXGIDevice>().and_then(|d| d.GetAdapter()) {
        if let Ok(d) = adapter.GetDesc() {
            name = utf16(&d.Description);
            vend = vendor(d.VendorId);
        }
        if let Ok(v) = adapter.CheckInterfaceSupport(&IDXGIDevice::IID) {
            let v = v as u64;
            driver = format!("{}.{}.{}.{}", v >> 48, (v >> 32) & 0xFFFF, (v >> 16) & 0xFFFF, v & 0xFFFF);
        }
    }

    let (mut h264, mut hevc, mut hevc10, mut av1) = (false, false, false, false);
    const AV1_PROFILE0: GUID = GUID::from_u128(0xb8be4ccb_cf53_46ba_8d59_d6b8a6da5d2a);
    if let Ok(vd) = device.cast::<ID3D11VideoDevice>() {
        for i in 0..vd.GetVideoDecoderProfileCount() {
            if let Ok(p) = vd.GetVideoDecoderProfile(i) {
                if p == D3D11_DECODER_PROFILE_H264_VLD_NOFGT {
                    h264 = true;
                } else if p == D3D11_DECODER_PROFILE_HEVC_VLD_MAIN {
                    hevc = true;
                } else if p == D3D11_DECODER_PROFILE_HEVC_VLD_MAIN10 {
                    hevc10 = true;
                } else if p == AV1_PROFILE0 {
                    av1 = true;
                }
            }
        }
    }
    let yn = |b: bool| if b { "yes" } else { "no" };
    let summary = format!(
        "{name} ({vend}), driver {driver}; hardware decode: H.264 {}, HEVC {}, HEVC 10-bit {}, AV1 {}",
        yn(h264),
        yn(hevc),
        yn(hevc10),
        yn(av1)
    );
    log(&format!("gpu: in use: {summary}"));
    GpuInfo { summary, h264, hevc }
}
