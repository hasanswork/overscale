//! CPU, memory and GPU load of this process, read once a second.
use windows::core::w;
use windows::Win32::Foundation::FILETIME;
use windows::Win32::System::Performance::*;
use windows::Win32::System::ProcessStatus::{K32GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS};
use windows::Win32::System::Threading::{GetCurrentProcess, GetCurrentProcessId, GetProcessTimes};

pub struct Sample {
    pub cpu: f64, // percent of one core
    pub mem_mb: f64,
    pub gpu_app: Option<f64>,
    pub gpu_total: Option<f64>,
}

pub struct SysMon {
    last_cpu: u64,
    last_at: std::time::Instant,
    query: Option<(PDH_HQUERY, PDH_HCOUNTER)>,
    pid_tag: String,
}

fn ft(f: FILETIME) -> u64 {
    ((f.dwHighDateTime as u64) << 32) | f.dwLowDateTime as u64
}

fn cpu_100ns() -> u64 {
    unsafe {
        let (mut c, mut e, mut k, mut u) = (FILETIME::default(), FILETIME::default(), FILETIME::default(), FILETIME::default());
        if GetProcessTimes(GetCurrentProcess(), &mut c, &mut e, &mut k, &mut u).is_ok() {
            ft(k) + ft(u)
        } else {
            0
        }
    }
}

impl SysMon {
    pub fn new() -> Self {
        let mut query = None;
        unsafe {
            let mut q = PDH_HQUERY::default();
            if PdhOpenQueryW(None, 0, &mut q) == 0 {
                let mut c = PDH_HCOUNTER::default();
                if PdhAddEnglishCounterW(q, w!("\\GPU Engine(*)\\Utilization Percentage"), 0, &mut c) == 0 {
                    PdhCollectQueryData(q);
                    query = Some((q, c));
                }
            }
        }
        SysMon {
            last_cpu: cpu_100ns(),
            last_at: std::time::Instant::now(),
            query,
            pid_tag: format!("pid_{}_", unsafe { GetCurrentProcessId() }),
        }
    }

    pub fn sample(&mut self) -> Sample {
        let cpu_now = cpu_100ns();
        let dt = self.last_at.elapsed().as_secs_f64().max(0.001);
        let cpu = (cpu_now - self.last_cpu) as f64 / 1e7 / dt * 100.0;
        self.last_cpu = cpu_now;
        self.last_at = std::time::Instant::now();

        let mem_mb = unsafe {
            let mut m = PROCESS_MEMORY_COUNTERS::default();
            let size = std::mem::size_of::<PROCESS_MEMORY_COUNTERS>() as u32;
            if K32GetProcessMemoryInfo(GetCurrentProcess(), &mut m, size).as_bool() {
                m.WorkingSetSize as f64 / 1_048_576.0
            } else {
                0.0
            }
        };

        let (gpu_app, gpu_total) = self.gpu().map(|(a, t)| (Some(a), Some(t))).unwrap_or((None, None));
        Sample { cpu, mem_mb, gpu_app, gpu_total }
    }

    /// (this process, whole GPU). Whole GPU = the busiest engine type, the way Task Manager shows it.
    fn gpu(&mut self) -> Option<(f64, f64)> {
        let (q, c) = self.query?;
        unsafe {
            if PdhCollectQueryData(q) != 0 {
                return None;
            }
            let (mut size, mut count) = (0u32, 0u32);
            PdhGetFormattedCounterArrayW(c, PDH_FMT_DOUBLE, &mut size, &mut count, None);
            if size == 0 {
                return None;
            }
            // u64 storage keeps the buffer aligned for the item structs.
            let mut buf = vec![0u64; size as usize / 8 + 2];
            let items = buf.as_mut_ptr() as *mut PDH_FMT_COUNTERVALUE_ITEM_W;
            if PdhGetFormattedCounterArrayW(c, PDH_FMT_DOUBLE, &mut size, &mut count, Some(items)) != 0 {
                return None;
            }
            let mut app = 0.0;
            let mut by_type: std::collections::HashMap<String, f64> = std::collections::HashMap::new();
            for i in 0..count as usize {
                let item = &*items.add(i);
                let name = item.szName.to_string().unwrap_or_default();
                let v = item.FmtValue.Anonymous.doubleValue;
                if name.contains(&self.pid_tag) {
                    app += v;
                }
                let ty = name.rsplit("engtype_").next().unwrap_or("").to_string();
                *by_type.entry(ty).or_insert(0.0) += v;
            }
            let total = by_type.values().cloned().fold(0.0, f64::max);
            Some((app.min(100.0), total.min(100.0)))
        }
    }
}
