//! Decode and display. Media Foundation decoder on a Direct3D 11 device (DXVA hardware decode),
//! output stays in GPU memory as an NV12 texture, and the Direct3D 11 video processor converts
//! and scales it straight into the swap chain. No pixel data touches the CPU on that path.
use crate::gpu;
use crate::net::Frame;
use crate::shared::*;
use std::collections::HashMap;
use std::ffi::c_void;
use std::mem::ManuallyDrop;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::sync::Arc;
use std::time::Duration;
use windows::core::{Interface, Result, BOOL};
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Direct3D::*;
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::*;
use windows::Win32::Graphics::Dxgi::*;
use windows::Win32::Media::MediaFoundation::*;
use windows::Win32::System::Com::*;

pub fn start(hwnd: isize, shared: Arc<Shared>, rx: Receiver<Frame>) {
    let _ = std::thread::Builder::new().name("video".into()).spawn(move || {
        if let Err(e) = unsafe { run(hwnd, &shared, rx) } {
            let msg = format!("Video pipeline failed: {e}");
            log(&msg);
            *shared.fatal.lock().unwrap() = Some(msg);
        }
    });
}

// ---------------------------------------------------------------- renderer

struct Renderer {
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    vdev: ID3D11VideoDevice,
    vctx: ID3D11VideoContext,
    swap: IDXGISwapChain1,
    tearing: bool,
    vp: Option<(ID3D11VideoProcessorEnumerator, ID3D11VideoProcessor, (u32, u32, u32, u32))>,
    out_view: Option<ID3D11VideoProcessorOutputView>,
    in_views: HashMap<(usize, u32), ID3D11VideoProcessorInputView>,
    upload: Option<(ID3D11Texture2D, u32, u32)>,
    bb: (u32, u32),
}

impl Renderer {
    unsafe fn new(hwnd: HWND, shared: &Shared) -> Result<Self> {
        let mut device = None;
        let mut context = None;
        let levels = [D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0];
        D3D11CreateDevice(
            None,
            D3D_DRIVER_TYPE_HARDWARE,
            HMODULE::default(),
            D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            Some(&levels),
            D3D11_SDK_VERSION,
            Some(&mut device),
            None,
            Some(&mut context),
        )?;
        let device: ID3D11Device = device.unwrap();
        let context: ID3D11DeviceContext = context.unwrap();
        // The decoder uses this device from inside Media Foundation.
        if let Ok(mt) = device.cast::<ID3D11Multithread>() {
            let _ = mt.SetMultithreadProtected(true);
        }
        let dxgi: IDXGIDevice1 = device.cast()?;
        let _ = dxgi.SetMaximumFrameLatency(1);
        let factory: IDXGIFactory2 = dxgi.GetAdapter()?.GetParent()?;
        let mut allow = BOOL(0);
        let tearing = factory
            .cast::<IDXGIFactory5>()
            .and_then(|f| {
                f.CheckFeatureSupport(
                    DXGI_FEATURE_PRESENT_ALLOW_TEARING,
                    &mut allow as *mut _ as *mut c_void,
                    std::mem::size_of::<BOOL>() as u32,
                )
            })
            .is_ok()
            && allow.as_bool();
        let desc = DXGI_SWAP_CHAIN_DESC1 {
            Width: 0,
            Height: 0,
            Format: DXGI_FORMAT_B8G8R8A8_UNORM,
            SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
            BufferUsage: DXGI_USAGE_RENDER_TARGET_OUTPUT,
            BufferCount: 2,
            Scaling: DXGI_SCALING_STRETCH,
            SwapEffect: DXGI_SWAP_EFFECT_FLIP_DISCARD,
            AlphaMode: DXGI_ALPHA_MODE_IGNORE,
            Flags: if tearing { DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING.0 as u32 } else { 0 },
            ..Default::default()
        };
        let swap = factory.CreateSwapChainForHwnd(&device, hwnd, &desc, None, None)?;
        let _ = factory.MakeWindowAssociation(hwnd, DXGI_MWA_NO_ALT_ENTER);
        let d = swap.GetDesc1()?;
        let info = format!(
            "Direct3D 11 video processor, flip swap chain, no v-sync wait{}",
            if tearing { ", tearing allowed" } else { "" }
        );
        log(&format!("render: {info}"));
        *shared.renderer.lock().unwrap() = info;
        Ok(Renderer {
            vdev: device.cast()?,
            vctx: context.cast()?,
            device,
            context,
            swap,
            tearing,
            vp: None,
            out_view: None,
            in_views: HashMap::new(),
            upload: None,
            bb: (d.Width, d.Height),
        })
    }

    unsafe fn resize(&mut self, w: u32, h: u32) -> Result<()> {
        if w == 0 || h == 0 || (w, h) == self.bb {
            return Ok(());
        }
        self.out_view = None;
        self.context.ClearState();
        let flags = if self.tearing { DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING } else { DXGI_SWAP_CHAIN_FLAG(0) };
        self.swap.ResizeBuffers(0, w, h, DXGI_FORMAT_UNKNOWN, flags)?;
        self.bb = (w, h);
        Ok(())
    }

    /// Draws one NV12 texture, letterboxed, and presents at once.
    unsafe fn draw(&mut self, tex: &ID3D11Texture2D, slice: u32, vw: u32, vh: u32, shared: &Shared) -> Result<()> {
        let (bw, bh) = self.bb;
        if bw == 0 || bh == 0 {
            return Ok(());
        }
        let key = (vw, vh, bw, bh);
        if self.vp.as_ref().map(|v| v.2) != Some(key) {
            let cd = D3D11_VIDEO_PROCESSOR_CONTENT_DESC {
                InputFrameFormat: D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE,
                InputWidth: vw,
                InputHeight: vh,
                OutputWidth: bw,
                OutputHeight: bh,
                Usage: D3D11_VIDEO_USAGE_PLAYBACK_NORMAL,
                ..Default::default()
            };
            let en = self.vdev.CreateVideoProcessorEnumerator(&cd)?;
            let vp = self.vdev.CreateVideoProcessor(&en, 0)?;
            // BT.709 limited range in (what the host captures), full-range RGB out.
            let input = D3D11_VIDEO_PROCESSOR_COLOR_SPACE { _bitfield: (1 << 2) | (1 << 4) };
            let output = D3D11_VIDEO_PROCESSOR_COLOR_SPACE { _bitfield: 0 };
            self.vctx.VideoProcessorSetStreamColorSpace(&vp, 0, &input);
            self.vctx.VideoProcessorSetOutputColorSpace(&vp, &output);
            self.vctx.VideoProcessorSetStreamFrameFormat(&vp, 0, D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
            // Sharpening is off: it gave text hard, haloed edges. Plain smooth stretching instead.
            let how = if SHARPEN { sharper_scaling(&self.vctx, &en, &vp, vw, vh, bw, bh) } else { format!("{vw}x{vh} stretched to {bw}x{bh}, smooth (no sharpening)") };
            if *shared.scaler.lock().unwrap() != how {
                log(&format!("scaling: {how}"));
                *shared.scaler.lock().unwrap() = how;
            }
            self.vp = Some((en, vp, key));
            self.out_view = None;
            self.in_views.clear();
        }
        let (en, vp, _) = self.vp.as_ref().unwrap();

        if self.out_view.is_none() {
            let bb: ID3D11Texture2D = self.swap.GetBuffer(0)?;
            let d = D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC {
                ViewDimension: D3D11_VPOV_DIMENSION_TEXTURE2D,
                Anonymous: D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC_0 { Texture2D: D3D11_TEX2D_VPOV { MipSlice: 0 } },
            };
            let mut v = None;
            self.vdev.CreateVideoProcessorOutputView(&bb, en, &d, Some(&mut v))?;
            self.out_view = v;
        }

        let vkey = (tex.as_raw() as usize, slice);
        if !self.in_views.contains_key(&vkey) {
            if self.in_views.len() > 64 {
                self.in_views.clear();
            }
            let d = D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC {
                FourCC: 0,
                ViewDimension: D3D11_VPIV_DIMENSION_TEXTURE2D,
                Anonymous: D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC_0 {
                    Texture2D: D3D11_TEX2D_VPIV { MipSlice: 0, ArraySlice: slice },
                },
            };
            let mut v = None;
            self.vdev.CreateVideoProcessorInputView(tex, en, &d, Some(&mut v))?;
            self.in_views.insert(vkey, v.unwrap());
        }
        let view = self.in_views.get(&vkey).unwrap();

        // Letterbox: keep the host's aspect ratio.
        let scale = (bw as f64 / vw as f64).min(bh as f64 / vh as f64);
        let (dw, dh) = ((vw as f64 * scale).round() as i32, (vh as f64 * scale).round() as i32);
        let (l, t) = ((bw as i32 - dw) / 2, (bh as i32 - dh) / 2);
        let dst = RECT { left: l, top: t, right: l + dw, bottom: t + dh };
        let src = RECT { left: 0, top: 0, right: vw as i32, bottom: vh as i32 };
        let full = RECT { left: 0, top: 0, right: bw as i32, bottom: bh as i32 };
        *shared.dest.lock().unwrap() = (dst.left, dst.top, dst.right, dst.bottom);
        self.vctx.VideoProcessorSetStreamSourceRect(vp, 0, true, Some(&src));
        self.vctx.VideoProcessorSetStreamDestRect(vp, 0, true, Some(&dst));
        self.vctx.VideoProcessorSetOutputTargetRect(vp, true, Some(&full));

        let mut stream = D3D11_VIDEO_PROCESSOR_STREAM {
            Enable: true.into(),
            pInputSurface: ManuallyDrop::new(Some(view.clone())),
            ..Default::default()
        };
        let r = self.vctx.VideoProcessorBlt(vp, self.out_view.as_ref().unwrap(), 0, std::slice::from_ref(&stream));
        ManuallyDrop::drop(&mut stream.pInputSurface);
        r?;
        let flags = if self.tearing { DXGI_PRESENT_ALLOW_TEARING } else { DXGI_PRESENT(0) };
        self.swap.Present(0, flags).ok()?;
        Ok(())
    }

    /// Software-decode fallback only: copy a system-memory NV12 frame into a GPU texture.
    unsafe fn upload_nv12(&mut self, buf: &IMFMediaBuffer, w: u32, h: u32, coded_h: u32) -> Result<ID3D11Texture2D> {
        if self.upload.as_ref().map(|u| (u.1, u.2)) != Some((w, h)) {
            let d = D3D11_TEXTURE2D_DESC {
                Width: w,
                Height: h,
                MipLevels: 1,
                ArraySize: 1,
                Format: DXGI_FORMAT_NV12,
                SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                Usage: D3D11_USAGE_DYNAMIC,
                BindFlags: D3D11_BIND_SHADER_RESOURCE.0 as u32,
                CPUAccessFlags: D3D11_CPU_ACCESS_WRITE.0 as u32,
                ..Default::default()
            };
            let mut t = None;
            self.device.CreateTexture2D(&d, None, Some(&mut t))?;
            self.upload = Some((t.unwrap(), w, h));
            self.in_views.clear();
        }
        let tex = self.upload.as_ref().unwrap().0.clone();
        let two_d: IMF2DBuffer = buf.cast()?;
        let mut scan0 = std::ptr::null_mut();
        let mut pitch = 0i32;
        two_d.Lock2D(&mut scan0, &mut pitch)?;
        let mut map = D3D11_MAPPED_SUBRESOURCE::default();
        let r = self.context.Map(&tex, 0, D3D11_MAP_WRITE_DISCARD, 0, Some(&mut map));
        if r.is_ok() {
            let (sp, dp) = (pitch as usize, map.RowPitch as usize);
            let dst = map.pData as *mut u8;
            for y in 0..h as usize {
                std::ptr::copy_nonoverlapping(scan0.add(y * sp), dst.add(y * dp), w as usize);
            }
            let (suv, duv) = (scan0.add(sp * coded_h as usize), dst.add(dp * h as usize));
            for y in 0..(h / 2) as usize {
                std::ptr::copy_nonoverlapping(suv.add(y * sp), duv.add(y * dp), w as usize);
            }
            self.context.Unmap(&tex, 0);
        }
        let _ = two_d.Unlock2D();
        r?;
        Ok(tex)
    }
}

// ---------------------------------------------------------------- decoder

struct Decoder {
    mft: IMFTransform,
    hardware: bool,
    provides_samples: bool,
    out_size: u32,
    coded_h: u32,
    name: String,
}

unsafe fn friendly_name(act: &IMFActivate) -> String {
    let mut p = windows::core::PWSTR::null();
    let mut len = 0u32;
    if act.GetAllocatedString(&MFT_FRIENDLY_NAME_Attribute, &mut p, &mut len).is_ok() && !p.is_null() {
        let s = p.to_string().unwrap_or_default();
        CoTaskMemFree(Some(p.0 as *const c_void));
        s
    } else {
        "decoder".into()
    }
}

/// True when Windows has a decoder for this video format installed.
unsafe fn decoder_installed(subtype: windows::core::GUID) -> bool {
    let input = MFT_REGISTER_TYPE_INFO { guidMajorType: MFMediaType_Video, guidSubtype: subtype };
    let mut list: *mut Option<IMFActivate> = std::ptr::null_mut();
    let mut count = 0u32;
    if MFTEnumEx(MFT_CATEGORY_VIDEO_DECODER, MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER, Some(&input), None, &mut list, &mut count).is_err() {
        return false;
    }
    for i in 0..count as usize {
        drop((*list.add(i)).take());
    }
    if !list.is_null() {
        CoTaskMemFree(Some(list as *const c_void));
    }
    count > 0
}

const SHARPEN: bool = false;

/// Makes a picture smaller than the window look sharper when it is stretched to fit. Uses the
/// graphics card's own video upscaling where the driver offers it (NVIDIA RTX Video Super
/// Resolution, Intel Video Super Resolution), and its edge sharpening otherwise. Each step is
/// a request the driver may refuse; a refusal changes nothing. Returns what is in use, for the log.
unsafe fn sharper_scaling(
    vctx: &ID3D11VideoContext,
    en: &ID3D11VideoProcessorEnumerator,
    vp: &ID3D11VideoProcessor,
    vw: u32,
    vh: u32,
    bw: u32,
    bh: u32,
) -> String {
    if bw <= vw && bh <= vh {
        return "picture shown at its own size or smaller, no upscaling".into();
    }
    let mut used = Vec::new();
    // NVIDIA RTX Video Super Resolution (the interface mpv and Chromium use): version 1, method 2 = super resolution.
    const NVIDIA: windows::core::GUID = windows::core::GUID::from_u128(0xd43ce1b3_1f4b_48ac_baee_c3c25375e6f7);
    let nv: [u32; 3] = [1, 2, 1];
    if vctx.VideoProcessorSetStreamExtension(vp, 0, &NVIDIA, 12, nv.as_ptr() as *const c_void) >= 0 {
        used.push("NVIDIA super resolution requested");
    }
    // Intel Video Super Resolution: version 3, pre-processing mode, scaling = super resolution.
    const INTEL: windows::core::GUID = windows::core::GUID::from_u128(0xedd1d4b9_8659_4cbc_a4d6_9831a2163ac3);
    #[repr(C)]
    struct IntelExt {
        function: u32,
        param: *const c_void,
    }
    let (version, mode, scaling) = (3u32, 1u32, 2u32);
    let mut intel_ok = true;
    for (function, value) in [(0x01u32, &version), (0x20, &mode), (0x37, &scaling)] {
        let e = IntelExt { function, param: value as *const u32 as *const c_void };
        if vctx.VideoProcessorSetStreamExtension(vp, 0, &INTEL, std::mem::size_of::<IntelExt>() as u32, &e as *const IntelExt as *const c_void) < 0 {
            intel_ok = false;
            break;
        }
    }
    if intel_ok {
        used.push("Intel super resolution requested");
    }
    // Edge sharpening, part of the standard video processor, at the middle of the driver's range.
    let mut caps = D3D11_VIDEO_PROCESSOR_CAPS::default();
    if en.GetVideoProcessorCaps(&mut caps).is_ok() && caps.FilterCaps & D3D11_VIDEO_PROCESSOR_FILTER_CAPS_EDGE_ENHANCEMENT.0 as u32 != 0 {
        if let Ok(r) = en.GetVideoProcessorFilterRange(D3D11_VIDEO_PROCESSOR_FILTER_EDGE_ENHANCEMENT) {
            let level = r.Default + (r.Maximum - r.Default) / 2;
            vctx.VideoProcessorSetStreamFilter(vp, 0, D3D11_VIDEO_PROCESSOR_FILTER_EDGE_ENHANCEMENT, true, level);
            used.push("edge sharpening on");
        }
    }
    if used.is_empty() {
        format!("{vw}x{vh} stretched to {bw}x{bh}, this graphics card offers no sharper scaling")
    } else {
        format!("{vw}x{vh} stretched to {bw}x{bh}: {}", used.join(", "))
    }
}

impl Decoder {
    /// `manager` = Some: hardware decode on the D3D11 device. None: software decode.
    unsafe fn new(codec: u8, w: u32, h: u32, manager: Option<&IMFDXGIDeviceManager>) -> Result<Self> {
        let subtype = if codec == 1 { MFVideoFormat_HEVC } else { MFVideoFormat_H264 };
        let input = MFT_REGISTER_TYPE_INFO { guidMajorType: MFMediaType_Video, guidSubtype: subtype };
        let mut list: *mut Option<IMFActivate> = std::ptr::null_mut();
        let mut count = 0u32;
        MFTEnumEx(
            MFT_CATEGORY_VIDEO_DECODER,
            MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER,
            Some(&input),
            None,
            &mut list,
            &mut count,
        )?;
        let mut found: Option<(IMFTransform, String)> = None;
        for i in 0..count as usize {
            let act = (*list.add(i)).take();
            if let (None, Some(act)) = (&found, &act) {
                if let Ok(t) = act.ActivateObject::<IMFTransform>() {
                    found = Some((t, friendly_name(act)));
                }
            }
        }
        if !list.is_null() {
            CoTaskMemFree(Some(list as *const c_void));
        }
        let Some((mft, name)) = found else {
            return Err(windows::core::Error::new(
                E_FAIL,
                if codec == 1 {
                    "No HEVC decoder on this PC (install \"HEVC Video Extensions\", or start the host with --codec h264)"
                } else {
                    "No H.264 decoder found on this PC"
                },
            ));
        };

        let mut hardware = false;
        if let Ok(attrs) = mft.GetAttributes() {
            let _ = attrs.SetUINT32(&CODECAPI_AVLowLatencyMode, 1); // one frame in, one frame out
            let _ = attrs.SetUINT32(&MF_LOW_LATENCY, 1);
            if let Some(m) = manager {
                if attrs.GetUINT32(&MF_SA_D3D11_AWARE).unwrap_or(0) != 0 {
                    hardware = mft.ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, m.as_raw() as usize).is_ok();
                }
            }
        }

        let ty = MFCreateMediaType()?;
        ty.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
        ty.SetGUID(&MF_MT_SUBTYPE, &subtype)?;
        ty.SetUINT64(&MF_MT_FRAME_SIZE, ((w as u64) << 32) | h as u64)?;
        ty.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
        mft.SetInputType(0, &ty, 0)?;

        let mut d = Decoder { mft, hardware, provides_samples: false, out_size: 0, coded_h: h, name };
        d.set_output_nv12()?;
        d.mft.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)?;
        d.mft.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)?;
        Ok(d)
    }

    unsafe fn set_output_nv12(&mut self) -> Result<()> {
        let mut i = 0;
        loop {
            let ty = self.mft.GetOutputAvailableType(0, i)?;
            if ty.GetGUID(&MF_MT_SUBTYPE)? == MFVideoFormat_NV12 {
                self.mft.SetOutputType(0, &ty, 0)?;
                if let Ok(size) = ty.GetUINT64(&MF_MT_FRAME_SIZE) {
                    self.coded_h = (size & 0xFFFF_FFFF) as u32;
                }
                break;
            }
            i += 1;
        }
        let info = self.mft.GetOutputStreamInfo(0)?;
        self.provides_samples = info.dwFlags
            & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0 as u32 | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES.0 as u32)
            != 0;
        self.out_size = info.cbSize;
        Ok(())
    }

    /// Feeds one Annex-B frame, returns the newest decoded picture (normally exactly one).
    unsafe fn decode(&mut self, data: &[u8], pts: u64) -> Result<Option<IMFSample>> {
        let buf = MFCreateMemoryBuffer(data.len() as u32)?;
        let mut p = std::ptr::null_mut();
        buf.Lock(&mut p, None, None)?;
        std::ptr::copy_nonoverlapping(data.as_ptr(), p, data.len());
        buf.Unlock()?;
        buf.SetCurrentLength(data.len() as u32)?;
        let sample = MFCreateSample()?;
        sample.AddBuffer(&buf)?;
        sample.SetSampleTime(pts as i64 * 10)?;

        let mut last = None;
        if let Err(e) = self.mft.ProcessInput(0, &sample, 0) {
            if e.code() != MF_E_NOTACCEPTING {
                return Err(e);
            }
            if let Some(s) = self.drain()? {
                last = Some(s);
            }
            self.mft.ProcessInput(0, &sample, 0)?;
        }
        if let Some(s) = self.drain()? {
            last = Some(s);
        }
        Ok(last)
    }

    unsafe fn drain(&mut self) -> Result<Option<IMFSample>> {
        let mut last = None;
        loop {
            let mut out = [MFT_OUTPUT_DATA_BUFFER::default()];
            if !self.provides_samples {
                let s = MFCreateSample()?;
                s.AddBuffer(&MFCreateMemoryBuffer(self.out_size.max(1))?)?;
                out[0].pSample = ManuallyDrop::new(Some(s));
            }
            let mut status = 0u32;
            let r = self.mft.ProcessOutput(0, &mut out, &mut status);
            let sample = ManuallyDrop::take(&mut out[0].pSample);
            let _events = ManuallyDrop::take(&mut out[0].pEvents);
            match r {
                Ok(()) => last = sample,
                Err(e) if e.code() == MF_E_TRANSFORM_NEED_MORE_INPUT => break,
                Err(e) if e.code() == MF_E_TRANSFORM_STREAM_CHANGE => self.set_output_nv12()?,
                Err(e) => return Err(e),
            }
        }
        Ok(last)
    }
}

// ---------------------------------------------------------------- thread

struct Shown {
    _sample: IMFSample, // keeps the decoder's texture alive while it is on screen
    tex: ID3D11Texture2D,
    slice: u32,
}

unsafe fn texture_of(r: &mut Renderer, dec: &Decoder, sample: &IMFSample, w: u32, h: u32) -> Result<(ID3D11Texture2D, u32)> {
    let buf = sample.GetBufferByIndex(0)?;
    if let Ok(dxgi) = buf.cast::<IMFDXGIBuffer>() {
        let mut raw: *mut c_void = std::ptr::null_mut();
        dxgi.GetResource(&ID3D11Texture2D::IID, &mut raw)?;
        let tex = ID3D11Texture2D::from_raw(raw);
        return Ok((tex, dxgi.GetSubresourceIndex()?));
    }
    Ok((r.upload_nv12(&buf, w, h, dec.coded_h)?, 0))
}

unsafe fn run(hwnd: isize, shared: &Shared, rx: Receiver<Frame>) -> Result<()> {
    CoInitializeEx(None, COINIT_MULTITHREADED).ok()?;
    MFStartup(MF_VERSION, MFSTARTUP_FULL)?;
    let mut r = Renderer::new(HWND(hwnd as *mut c_void), shared)?;
    let info = gpu::detect(&r.device);
    // Tell the Mac what this PC decodes in hardware: it sends HEVC (sharper at the same data rate)
    // only when the GPU and an installed decoder both support it, otherwise H.264.
    let hevc = info.hevc && decoder_installed(MFVideoFormat_HEVC);
    log(&format!("decoder: hardware HEVC {}", if hevc { "available, asking the Mac for HEVC" } else { "not available, asking the Mac for H.264" }));
    shared.caps.store(0x81 | if hevc { 2 } else { 0 }, Relaxed);
    *shared.gpu.lock().unwrap() = info.summary.clone();

    let mut token = 0u32;
    let mut manager: Option<IMFDXGIDeviceManager> = None;
    MFCreateDXGIDeviceManager(&mut token, &mut manager)?;
    let manager = manager.unwrap();
    manager.ResetDevice(&r.device, token)?;

    let mut decoder: Option<Decoder> = None;
    let mut session = 0u32;
    let mut allow_hw = true;
    let mut errors_in_a_row = 0u32;
    let mut hw_failures = 0u32;
    let mut shown: Option<Shown> = None;
    let (mut vw, mut vh) = (0u32, 0u32);

    while !shared.quit.load(Relaxed) {
        let frame = match rx.recv_timeout(Duration::from_millis(20)) {
            Ok(f) => Some(f),
            Err(RecvTimeoutError::Timeout) => None,
            Err(RecvTimeoutError::Disconnected) => break,
        };

        if shared.resized.swap(false, Relaxed) | shared.redraw.swap(false, Relaxed) {
            let (cw, ch) = (shared.client_w.load(Relaxed), shared.client_h.load(Relaxed));
            if let Err(e) = r.resize(cw, ch) {
                log(&format!("render: resize failed: {e}"));
            }
            if frame.is_none() {
                if let Some(s) = &shown {
                    let _ = r.draw(&s.tex, s.slice, vw, vh, shared);
                }
            }
        }
        let Some(frame) = frame else { continue };
        let behind = shared.queue_depth.fetch_sub(1, Relaxed) - 1;

        let s = shared.session.load(Relaxed);
        if s == session && decoder.is_none() && shared.codec.load(Relaxed) == 1 {
            continue; // waiting for the Mac to switch to H.264
        }
        if s != session || decoder.is_none() {
            session = s;
            vw = shared.width.load(Relaxed);
            vh = shared.height.load(Relaxed);
            let codec = shared.codec.load(Relaxed);
            shown = None;
            r.in_views.clear();
            let supported = if codec == 1 { info.hevc } else { info.h264 };
            if allow_hw && !supported {
                log("decoder: this GPU reports no hardware profile for the codec, trying anyway");
            }
            let mut made = if allow_hw { Decoder::new(codec, vw, vh, Some(&manager)).ok() } else { None };
            if made.is_none() && codec == 1 {
                // No hardware HEVC here after all: ask the Mac for H.264 instead of decoding HEVC on the CPU.
                log("decoder: hardware HEVC is not usable on this PC, asking the Mac for H.264");
                shared.caps.store(0x81, Relaxed);
                shared.rehello.store(true, Relaxed);
                decoder = None;
                continue;
            }
            if made.is_none() {
                made = Some(Decoder::new(codec, vw, vh, None)?);
            }
            let d = made.unwrap();
            let desc = format!(
                "{} - {}",
                d.name,
                if d.hardware { "HARDWARE (DXVA on Direct3D 11), low-latency mode" } else { "SOFTWARE (CPU) - hardware decode is NOT active" }
            );
            log(&format!("decoder: {desc}"));
            *shared.decoder.lock().unwrap() = desc;
            decoder = Some(d);
        }
        let dec = decoder.as_mut().unwrap();

        let t0 = now_us();
        match dec.decode(&frame.data, frame.pts) {
            Ok(Some(sample)) => {
                errors_in_a_row = 0;
                let t1 = now_us();
                // Frames are waiting behind this one: it is already stale, decode it (later frames
                // need it as a reference) but do not spend time showing it.
                if behind > 0 {
                    shared.counters.lock().unwrap().both(|a| {
                        a.dec_us += t1 - t0;
                        a.dec_n += 1;
                        a.skipped += 1;
                    });
                    continue;
                }
                match texture_of(&mut r, dec, &sample, vw, vh).and_then(|(tex, slice)| {
                    r.draw(&tex, slice, vw, vh, shared).map(|_| (tex, slice))
                }) {
                    Ok((tex, slice)) => {
                        let t2 = now_us();
                        let host_now = (t2 as i64 + shared.clock_offset.load(Relaxed)) as u64;
                        let e2e = host_now.saturating_sub(frame.pts);
                        shared.counters.lock().unwrap().both(|a| {
                            a.dec_us += t1 - t0;
                            a.dec_n += 1;
                            a.render_us += t2 - t1;
                            a.render_n += 1;
                            a.rendered += 1;
                            a.e2e_us += e2e;
                            a.e2e_n += 1;
                            a.e2e_max = a.e2e_max.max(e2e);
                        });
                        shown = Some(Shown { _sample: sample, tex, slice });
                    }
                    Err(e) => {
                        log(&format!("render: frame {} failed: {e}", frame.id));
                        r.vp = None;
                        r.out_view = None;
                        r.in_views.clear();
                    }
                }
            }
            Ok(None) => {}
            Err(e) => {
                errors_in_a_row += 1;
                shared.waiting_key.store(true, Relaxed);
                shared.counters.lock().unwrap().both(|a| a.decode_errors += 1);
                log(&format!("decoder: frame {} failed: {e}", frame.id));
                if errors_in_a_row >= 3 {
                    // Rebuild the decoder; after two failed hardware rebuilds, use software and say so.
                    if dec.hardware {
                        hw_failures += 1;
                        if hw_failures >= 2 {
                            allow_hw = false;
                            log("decoder: hardware decode keeps failing, switching to software decode");
                        }
                    }
                    errors_in_a_row = 0;
                    decoder = None;
                }
            }
        }
    }
    Ok(())
}
