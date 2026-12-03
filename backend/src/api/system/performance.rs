use std::{
    collections::HashMap,
    mem::size_of,
    ptr,
    sync::{LazyLock, Mutex},
    time::{Duration, Instant},
};

use serde::Serialize;
use windows::{
    core::{w, GUID, PCWSTR},
    Win32::{
        NetworkManagement::{
            IpHelper::{
                FreeMibTable, GetIfTable2, IF_TYPE_SOFTWARE_LOOPBACK, IF_TYPE_TUNNEL, MIB_IF_TABLE2,
            },
            Ndis::IfOperStatusUp,
        },
        Storage::FileSystem::GetDiskFreeSpaceExW,
        System::{
            Performance::{
                PdhAddEnglishCounterW, PdhCloseQuery, PdhCollectQueryData,
                PdhGetFormattedCounterValue, PdhOpenQueryW, PDH_CSTATUS_NEW_DATA,
                PDH_CSTATUS_VALID_DATA, PDH_FMT_COUNTERVALUE, PDH_FMT_DOUBLE, PDH_HCOUNTER,
                PDH_HQUERY,
            },
            SystemInformation::{GetWindowsDirectoryW, GlobalMemoryStatusEx, MEMORYSTATUSEX},
        },
    },
};

#[derive(Clone, Serialize)]
pub(super) struct Sample {
    sampled_at_ms: i64,
    warming_up: bool,
    cpu_pct: Option<f64>,
    memory: Option<Memory>,
    disk_pct: Option<f64>,
    system_volume: Option<Volume>,
    network: Option<Network>,
}

#[derive(Clone, Serialize)]
struct Memory {
    used_bytes: u64,
    total_bytes: u64,
}

#[derive(Clone, Serialize)]
struct Volume {
    name: String,
    free_bytes: u64,
    total_bytes: u64,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
struct Network {
    receive_bps: f64,
    send_bps: f64,
}

type Traffic = HashMap<GUID, (u64, u64)>;

struct Sampler {
    counters: Option<PerformanceCounters>,
    previous: Option<(Instant, Option<Traffic>, Sample)>,
}

pub(super) fn sample() -> Sample {
    static SAMPLER: LazyLock<Mutex<Sampler>> = LazyLock::new(|| {
        Mutex::new(Sampler {
            counters: None,
            previous: None,
        })
    });
    SAMPLER
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .collect()
}

impl Sampler {
    fn collect(&mut self) -> Sample {
        let now = Instant::now();
        // Share one sample between simultaneous requests and allow PDH enough time between readings.
        if let Some((previous, _, sample)) = &self.previous {
            if now.duration_since(*previous) < Duration::from_secs(1) {
                return sample.clone();
            }
        }

        let preceding = self
            .previous
            .as_ref()
            .filter(|(stamp, _, _)| now.duration_since(*stamp) <= Duration::from_secs(10));
        let warming_up = preceding.is_none();
        let (cpu_pct, disk_pct) = self
            .counters
            .get_or_insert_with(PerformanceCounters::open)
            .collect(warming_up);
        let traffic = network_counters();
        let network = preceding.and_then(|(stamp, bytes, _)| {
            network_rate(
                bytes.as_ref()?,
                traffic.as_ref()?,
                now.duration_since(*stamp),
            )
        });
        let sample = Sample {
            sampled_at_ms: (time::OffsetDateTime::now_utc().unix_timestamp_nanos() / 1_000_000)
                as i64,
            warming_up,
            cpu_pct,
            memory: memory(),
            disk_pct,
            system_volume: system_volume(),
            network,
        };
        self.previous = Some((now, traffic, sample.clone()));
        sample
    }
}

struct PerformanceCounters {
    query: PDH_HQUERY,
    cpu: Option<PDH_HCOUNTER>,
    disk_idle: Option<PDH_HCOUNTER>,
}

// The handles belong to this query and are only used through the sampler mutex.
unsafe impl Send for PerformanceCounters {}

impl PerformanceCounters {
    fn open() -> Self {
        let mut query = PDH_HQUERY::default();
        let opened = unsafe { PdhOpenQueryW(PCWSTR::null(), 0, &mut query) } == 0;
        if !opened {
            return Self {
                query: PDH_HQUERY::default(),
                cpu: None,
                disk_idle: None,
            };
        }
        let add = |path| {
            let mut counter = PDH_HCOUNTER::default();
            (unsafe { PdhAddEnglishCounterW(query, path, 0, &mut counter) } == 0).then_some(counter)
        };
        Self {
            query,
            cpu: add(w!(r"\Processor Information(_Total)\% Processor Time"))
                .or_else(|| add(w!(r"\Processor(_Total)\% Processor Time"))),
            disk_idle: add(w!(r"\PhysicalDisk(_Total)\% Idle Time")),
        }
    }

    fn collect(&self, warming_up: bool) -> (Option<f64>, Option<f64>) {
        if self.query.is_invalid() || unsafe { PdhCollectQueryData(self.query) } != 0 || warming_up
        {
            return (None, None);
        }
        let get = |counter: Option<PDH_HCOUNTER>| {
            let mut reading = PDH_FMT_COUNTERVALUE::default();
            let status = unsafe {
                PdhGetFormattedCounterValue(counter?, PDH_FMT_DOUBLE, None, &mut reading)
            };
            if status != 0
                || !matches!(
                    reading.CStatus,
                    PDH_CSTATUS_NEW_DATA | PDH_CSTATUS_VALID_DATA
                )
            {
                return None;
            }
            let value = unsafe { reading.Anonymous.doubleValue };
            value.is_finite().then(|| value.clamp(0.0, 100.0))
        };
        (get(self.cpu), get(self.disk_idle).map(|idle| 100.0 - idle))
    }
}

impl Drop for PerformanceCounters {
    fn drop(&mut self) {
        if !self.query.is_invalid() {
            unsafe {
                PdhCloseQuery(self.query);
            }
        }
    }
}

fn memory() -> Option<Memory> {
    let mut status = MEMORYSTATUSEX {
        dwLength: size_of::<MEMORYSTATUSEX>() as u32,
        ..Default::default()
    };
    unsafe { GlobalMemoryStatusEx(&mut status) }.ok()?;
    if status.ullTotalPhys == 0 {
        return None;
    }
    Some(Memory {
        total_bytes: status.ullTotalPhys,
        used_bytes: status.ullTotalPhys.checked_sub(status.ullAvailPhys)?,
    })
}

fn system_volume() -> Option<Volume> {
    let mut path = [0_u16; 260];
    let len = unsafe { GetWindowsDirectoryW(Some(&mut path)) } as usize;
    if !(3..path.len()).contains(&len) || path[1] != b':' as u16 || path[2] != b'\\' as u16 {
        return None;
    }
    let root = [path[0], path[1], path[2], 0];
    let (mut free_bytes, mut total_bytes) = (0, 0);
    unsafe {
        GetDiskFreeSpaceExW(
            PCWSTR(root.as_ptr()),
            Some(&mut free_bytes),
            Some(&mut total_bytes),
            None,
        )
    }
    .ok()?;
    (total_bytes > 0 && free_bytes <= total_bytes).then(|| Volume {
        name: String::from_utf16_lossy(&root[..2]),
        free_bytes,
        total_bytes,
    })
}

fn network_counters() -> Option<Traffic> {
    let mut table: *mut MIB_IF_TABLE2 = ptr::null_mut();
    // Windows allocates a variable-length table and releases it via FreeMibTable.
    unsafe {
        if GetIfTable2(&mut table).0 != 0 || table.is_null() {
            return None;
        }
        let count = (*table).NumEntries as usize;
        let rows = ptr::addr_of!((*table).Table)
            .cast::<windows::Win32::NetworkManagement::IpHelper::MIB_IF_ROW2>();
        let mut counters = Traffic::with_capacity(count);
        for index in 0..count {
            let row = &*rows.add(index);
            if row.OperStatus == IfOperStatusUp
                && !matches!(row.Type, IF_TYPE_SOFTWARE_LOOPBACK | IF_TYPE_TUNNEL)
            {
                counters.insert(row.InterfaceGuid, (row.InOctets, row.OutOctets));
            }
        }
        FreeMibTable(table.cast());
        Some(counters)
    }
}

fn network_rate(previous: &Traffic, current: &Traffic, elapsed: Duration) -> Option<Network> {
    let seconds = elapsed.as_secs_f64();
    if seconds == 0.0 {
        return None;
    }
    let mut rate = Network {
        receive_bps: 0.0,
        send_bps: 0.0,
    };
    let mut comparable = false;
    for (id, &(received, sent)) in current {
        if let Some(&(old_received, old_sent)) = previous.get(id) {
            if let (Some(receive), Some(send)) = (
                received.checked_sub(old_received),
                sent.checked_sub(old_sent),
            ) {
                comparable = true;
                rate.receive_bps += receive as f64 / seconds;
                rate.send_bps += send as f64 / seconds;
            }
        }
    }
    (comparable || (previous.is_empty() && current.is_empty())).then_some(rate)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn network_rates_ignore_new_and_reset_interface_counters() {
        let stable = GUID::from_u128(1);
        let reset = GUID::from_u128(2);
        let new = GUID::from_u128(3);
        let old = Traffic::from([(stable, (1000, 3000)), (reset, (1000, 2000))]);
        let current = Traffic::from([
            (stable, (3000, 7000)),
            (reset, (30, 40)),
            (new, (7000, 8000)),
        ]);
        assert_eq!(
            network_rate(&old, &current, Duration::from_secs(2)),
            Some(Network {
                receive_bps: 1000.0,
                send_bps: 2000.0,
            })
        );
        assert_eq!(
            network_rate(
                &old,
                &Traffic::from([(new, (100, 200))]),
                Duration::from_secs(2)
            ),
            None
        );
    }
}
