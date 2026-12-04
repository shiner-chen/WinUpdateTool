use serde_json::Value;

pub(super) fn enrich_nvme(mut disks: Vec<Value>) -> Vec<Value> {
    #[cfg(windows)]
    for disk in &mut disks {
        let number = disk["number"].as_u64().and_then(|number| u32::try_from(number).ok());
        if disk["bus_type"] != "NVMe" {
            continue;
        }
        let Some(number) = number else {
            disk["nvme_status"] = "unavailable".into();
            continue;
        };
        match windows_storage::read_health(number) {
            Ok(log) if !log.iter().all(|byte| *byte == 0) => {
                disk["nvme_status"] = "read".into();
                let mut health = decode_health(&log);
                if let (Some(target), Some(metrics)) = (disk["metrics"].as_object_mut(), health.as_object_mut()) {
                    target.append(metrics);
                }
            }
            Ok(_) => disk["nvme_status"] = "unavailable".into(),
            Err(error) => {
                let code = error.code().0 as u32;
                disk["nvme_status"] = match code {
                    0x80070005 => "denied",
                    0x80070001 | 0x80070032 | 0x80070057 => "unavailable",
                    _ => "failed",
                }.into();
            }
        }
    }
    disks
}

#[cfg(any(windows, test))]
fn decode_health(log: &[u8; 512]) -> Value {
    use serde_json::{json, Map};

    let counter = |offset: usize| u128::from_le_bytes(log[offset..offset + 16].try_into().unwrap());
    let mut metrics = Map::new();
    let mut add = |name: &str, value: Value| {
        metrics.insert(name.to_owned(), json!({ "value": value, "source": "NVMe SMART" }));
    };
    let kelvin = u16::from_le_bytes([log[1], log[2]]);
    if kelvin > 0 && kelvin < 473 {
        add("temperature_c", json!((f64::from(kelvin) - 273.15).round()));
    }
    if log[5] != u8::MAX {
        add("life_remaining_pct", json!(100_u8.saturating_sub(log[5])));
    }
    // NVMe reports data units rounded up in multiples of 1,000 512-byte units.
    for (key, offset) in [("bytes_read", 32), ("bytes_written", 48)] {
        let value = counter(offset);
        if value != 0 {
            if let Some(bytes) = value.checked_mul(512_000) {
                add(key, json!(bytes.to_string()));
            }
        }
    }
    add("power_on_hours", json!(counter(128).to_string()));
    add("media_errors", json!(counter(160).to_string()));
    add("critical_warning", json!(log[0]));
    Value::Object(metrics)
}

#[cfg(windows)]
mod windows_storage {
    use std::mem::size_of;
    use windows::{
        core::{Error, PCWSTR, Result},
        Win32::{
            Foundation::{CloseHandle, HANDLE, ERROR_INVALID_DATA},
            Storage::FileSystem::{CreateFileW, FILE_ATTRIBUTE_NORMAL, FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING},
            System::{
                IO::DeviceIoControl,
                Ioctl::{
                    IOCTL_STORAGE_QUERY_PROPERTY, NVMeDataTypeLogPage, PropertyStandardQuery,
                    ProtocolTypeNvme, StorageDeviceProtocolSpecificProperty,
                    STORAGE_PROTOCOL_DATA_DESCRIPTOR, STORAGE_PROTOCOL_SPECIFIC_DATA,
                },
            },
        },
    };

    const HEADER: usize = size_of::<STORAGE_PROTOCOL_DATA_DESCRIPTOR>();
    const PROTOCOL: usize = size_of::<STORAGE_PROTOCOL_SPECIFIC_DATA>();
    const QUERY_PREFIX: usize = 8;
    const LOG: usize = 512;

    struct DiskHandle(HANDLE);
    impl Drop for DiskHandle {
        fn drop(&mut self) {
            unsafe { let _ = CloseHandle(self.0); }
        }
    }

    pub(super) fn read_health(number: u32) -> Result<[u8; LOG]> {
        let path: Vec<u16> = format!(r"\\.\PhysicalDrive{number}").encode_utf16().chain([0]).collect();
        // The storage property query requires no write access.
        let handle = DiskHandle(unsafe {
            CreateFileW(
                PCWSTR(path.as_ptr()), 0, FILE_SHARE_READ | FILE_SHARE_WRITE, None,
                OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, None,
            )?
        });
        // Read the SMART/Health log at offset zero and retain asynchronous events.
        let query = [
            StorageDeviceProtocolSpecificProperty.0 as u32, PropertyStandardQuery.0 as u32,
            ProtocolTypeNvme.0 as u32, NVMeDataTypeLogPage.0 as u32, 2, 0,
            PROTOCOL as u32, LOG as u32, 0, 0, 0, 1,
        ];
        // Both input and output cover the full descriptor and 512-byte health log.
        let mut request = [0_u32; (HEADER + LOG) / size_of::<u32>()];
        request[..query.len()].copy_from_slice(&query);
        let mut reply = [0_u32; (HEADER + LOG) / size_of::<u32>()];
        let mut returned = 0;
        unsafe {
            DeviceIoControl(
                handle.0, IOCTL_STORAGE_QUERY_PROPERTY,
                Some(request.as_ptr().cast()), size_of::<[u32; (HEADER + LOG) / 4]>() as u32,
                Some(reply.as_mut_ptr().cast()), size_of::<[u32; (HEADER + LOG) / 4]>() as u32,
                Some(&mut returned), None,
            )?;
        }
        let offset = QUERY_PREFIX.saturating_add(reply[6] as usize);
        if reply[0] as usize != HEADER || reply[1] as usize != HEADER
            || reply[2] != ProtocolTypeNvme.0 as u32 || reply[3] != NVMeDataTypeLogPage.0 as u32
            || (reply[6] as usize) < PROTOCOL || (reply[7] as usize) < LOG
            || offset.saturating_add(LOG) > (returned as usize).min(HEADER + LOG)
        {
            return Err(Error::from_hresult(ERROR_INVALID_DATA.to_hresult()));
        }
        let bytes: Vec<u8> = reply.into_iter().flat_map(u32::to_le_bytes).collect();
        Ok(bytes[offset..offset + LOG].try_into().unwrap())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_nvme_health_without_truncating_high_counters() {
        let mut log = [0_u8; 512];
        log[0] = 2;
        log[1..3].copy_from_slice(&313_u16.to_le_bytes());
        log[5] = 9;
        log[32..48].copy_from_slice(&(1_u128 << 72).to_le_bytes());
        log[48..64].copy_from_slice(&3_u128.to_le_bytes());
        log[128..144].copy_from_slice(&456_u128.to_le_bytes());
        let data = decode_health(&log);
        assert_eq!(data["temperature_c"]["value"], 40.0);
        assert_eq!(data["life_remaining_pct"]["value"], 91);
        assert_eq!(data["bytes_read"]["value"], ((1_u128 << 72) * 512_000).to_string());
        assert_eq!(data["bytes_written"]["value"], "1536000");
        assert_eq!(data["power_on_hours"]["value"], "456");
        assert_eq!(data["critical_warning"]["value"], 2);

        log[5] = 120;
        assert_eq!(decode_health(&log)["life_remaining_pct"]["value"], 0);
        log[5] = u8::MAX;
        assert!(decode_health(&log).get("life_remaining_pct").is_none());
    }
}
