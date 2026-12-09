use std::{
    path::{Path, PathBuf},
    process::Stdio,
    sync::Arc,
    time::Duration,
};

use serde_json::{json, Value};
use tokio::{process::Command, sync::Semaphore, task::JoinSet, time::timeout};

const SOURCE: &str = "smartctl";
const EXE: &str = "smartctl.exe";
const DATABASE: &str = "drivedb.h";
const QUERY_TIMEOUT: Duration = Duration::from_secs(8);

pub(super) async fn enrich(disks: &mut [Value]) {
    let directory = tool_directory();
    let slots = Arc::new(Semaphore::new(4));
    let mut probes = JoinSet::new();
    for (index, disk) in disks.iter_mut().enumerate() {
        let Some(number) = disk["number"]
            .as_u64()
            .and_then(|value| u32::try_from(value).ok())
        else {
            disk["smartctl_status"] = "unavailable".into();
            continue;
        };
        let Some(directory) = directory.clone() else {
            disk["smartctl_status"] = "missing".into();
            continue;
        };
        let slots = Arc::clone(&slots);
        disk["smartctl_status"] = "failed".into();
        probes.spawn(async move {
            let result = timeout(QUERY_TIMEOUT, async {
                let _slot = slots.acquire().await.map_err(|_| "failed")?;
                run(&directory, number).await
            })
            .await
            .unwrap_or(Err("timeout"));
            (index, result)
        });
    }
    while let Some(result) = probes.join_next().await {
        if let Ok((index, result)) = result {
            let disk = &mut disks[index];
            disk["smartctl_status"] = match result {
                Ok(readings) => merge_readings(disk, &readings),
                Err(status) => status,
            }
            .into();
        }
    }
}

fn tool_directory() -> Option<PathBuf> {
    let program = std::env::current_exe().ok()?;
    let directory = program.parent()?.join("tools").join("smartmontools");
    if directory.join(EXE).is_file() && directory.join(DATABASE).is_file() {
        return Some(directory);
    }
    #[cfg(debug_assertions)]
    {
        let development = Path::new(env!("CARGO_MANIFEST_DIR")).join("../tools/smartmontools");
        if development.join(EXE).is_file() && development.join(DATABASE).is_file() {
            return Some(development);
        }
    }
    None
}

async fn run(directory: &Path, disk_number: u32) -> Result<Value, &'static str> {
    let output = Command::new(directory.join(EXE))
        .current_dir(directory)
        .args([
            "--all",
            "--log=devstat",
            "--json=v",
            "--nocheck=standby,0",
            "-B",
            DATABASE,
        ])
        .arg(format!("/dev/pd{disk_number}"))
        .creation_flags(0x0800_0000) // CREATE_NO_WINDOW
        .stdin(Stdio::null())
        .kill_on_drop(true)
        .output()
        .await
        .map_err(|error| match error.kind() {
            std::io::ErrorKind::NotFound => "missing",
            std::io::ErrorKind::PermissionDenied => "denied",
            _ => "failed",
        })?;
    serde_json::from_slice(&output.stdout).map_err(|_| "failed")
}

fn merge_readings(disk: &mut Value, smart: &Value) -> &'static str {
    let Some(status) = smart["smartctl"]["exit_status"].as_u64() else {
        return "failed";
    };
    // Bits 3–7 describe disk health/history. Bit 2 also permits partial results.
    if status & 1 != 0 {
        return "failed";
    }
    if status & 2 != 0 {
        let denied = smart["smartctl"]["messages"]
            .as_array()
            .into_iter()
            .flatten()
            .any(|message| {
                let text = message["string"]
                    .as_str()
                    .unwrap_or_default()
                    .to_ascii_lowercase();
                text.contains("permission denied")
                    || text.contains("access is denied")
                    || text.contains("access denied")
                    || text.contains("administrator")
            });
        return if denied { "denied" } else { "unavailable" };
    }

    let is_hdd = disk["media_type"] == "HDD";
    let Some(target) = disk["metrics"].as_object_mut() else {
        return "failed";
    };
    let mut readings = serde_json::Map::new();
    let mut add = |name: &str, value: Option<Value>| {
        if let Some(value) = value {
            readings.insert(name.into(), json!({"value": value, "source": SOURCE}));
        }
    };
    add(
        "temperature_c",
        smart["temperature"]["current"]
            .as_i64()
            .filter(|value| (-80..=200).contains(value))
            .map(Value::from),
    );
    add(
        "power_on_hours",
        counter_value(&smart["power_on_time"], "hours", 1),
    );
    add(
        "power_cycle_count",
        counter_value(smart, "power_cycle_count", 1),
    );
    add(
        if smart["device"]["protocol"] == "ATA" {
            "estimated_spare_pct"
        } else {
            "spare_pct"
        },
        percent(&smart["spare_available"]["current_percent"]),
    );
    add(
        "life_remaining_pct",
        life_remaining(&smart["endurance_used"]["current_percent"]),
    );
    add(
        "predict_failure",
        smart["smart_status"]["passed"]
            .as_bool()
            .map(|passed| Value::from(!passed)),
    );

    match smart["device"]["protocol"].as_str() {
        Some("ATA") => parse_ata(smart, is_hdd, &mut add),
        Some("NVMe") => parse_nvme(&smart["nvme_smart_health_information_log"], &mut add),
        Some("SCSI") => {
            let log = &smart["scsi_error_counter_log"];
            add(
                "read_uncorrected",
                counter_value(&log["read"], "total_uncorrected_errors", 1),
            );
            add(
                "write_uncorrected",
                counter_value(&log["write"], "total_uncorrected_errors", 1),
            );
        }
        _ => {}
    }
    if readings.is_empty() {
        return "unavailable";
    }
    for (name, reading) in readings {
        // Keep existing sources unless smartctl reports an additional health warning.
        if target.get(&name).is_none_or(Value::is_null)
            || (name == "predict_failure" && reading["value"] == true)
            || (name == "critical_warning"
                && reading["value"].as_u64().is_some_and(|value| value != 0)
                && target[&name]["value"] == 0)
        {
            target.insert(name, reading);
        }
    }
    "read"
}

fn parse_ata(smart: &Value, is_hdd: bool, add: &mut impl FnMut(&str, Option<Value>)) {
    const GIB: u128 = 1 << 30;
    add(
        "ata_errors",
        counter_value(&smart["ata_smart_error_log"]["summary"], "count", 1),
    );
    let Some(attributes) = smart["ata_smart_attributes"]["table"].as_array() else {
        return;
    };
    for attribute in attributes {
        let (metric, scale) = match attribute["name"].as_str().unwrap_or_default() {
            "Power_Cycle_Count" => ("power_cycle_count", 1),
            "Reallocated_Sector_Ct" if is_hdd => ("reallocated_sectors", 1),
            "Current_Pending_Sector" if is_hdd => ("pending_sectors", 1),
            "Offline_Uncorrectable" if is_hdd => ("offline_uncorrectable_sectors", 1),
            "Retired_Block_Count" => ("retired_blocks", 1),
            "Grown_Bad_Blocks" => ("grown_bad_blocks", 1),
            "Program_Fail_Count" => ("program_failures", 1),
            "Erase_Fail_Count" => ("erase_failures", 1),
            "Unexpect_Power_Loss_Ct" => ("unsafe_shutdowns", 1),
            "UDMA_CRC_Error_Count" => ("interface_crc_errors", 1),
            "Reported_Uncorrect" => ("reported_uncorrected", 1),
            "NAND_GiB_Written" => ("nand_bytes_written", GIB),
            "Lifetime_Writes_GiB" | "Host_Writes_GiB" => ("bytes_written", GIB),
            "Lifetime_Reads_GiB" | "Host_Reads_GiB" => ("bytes_read", GIB),
            "Host_Writes_32MiB" => ("bytes_written", 1 << 25),
            "Host_Reads_32MiB" => ("bytes_read", 1 << 25),
            _ => continue,
        };
        add(metric, counter_value(&attribute["raw"], "value", scale));
    }
}

fn parse_nvme(log: &Value, add: &mut impl FnMut(&str, Option<Value>)) {
    add(
        "life_remaining_pct",
        life_remaining(&log["percentage_used"]),
    );
    add("spare_pct", percent(&log["available_spare"]));
    add(
        "spare_threshold_pct",
        percent(&log["available_spare_threshold"]),
    );
    add(
        "critical_warning",
        log["critical_warning"]
            .as_u64()
            .filter(|value| *value <= 255)
            .map(Value::from),
    );
    for (metric, field, scale) in [
        ("bytes_read", "data_units_read", 512_000),
        ("bytes_written", "data_units_written", 512_000),
        ("power_cycle_count", "power_cycles", 1),
        ("power_on_hours", "power_on_hours", 1),
        ("unsafe_shutdowns", "unsafe_shutdowns", 1),
        ("media_errors", "media_errors", 1),
        ("error_log_entries", "num_err_log_entries", 1),
    ] {
        let value = counter_value(log, field, scale);
        // NVMe uses zero to indicate an unreported data-unit count.
        if scale == 1 || value.as_ref().and_then(Value::as_str) != Some("0") {
            add(metric, value);
        }
    }
}

fn counter_value(object: &Value, field: &str, scale: u128) -> Option<Value> {
    let exact = object[format!("{field}_s")]
        .as_str()
        .or_else(|| object[field].as_str());
    let count = exact
        .and_then(|value| value.parse::<u128>().ok())
        .or_else(|| object[field].as_u64().map(u128::from))?;
    Some(Value::from(count.checked_mul(scale)?.to_string()))
}

fn percent(value: &Value) -> Option<Value> {
    value
        .as_u64()
        .filter(|value| *value <= 100)
        .map(Value::from)
}

fn life_remaining(value: &Value) -> Option<Value> {
    value
        .as_u64()
        .filter(|value| *value < 255)
        .map(|value| Value::from(100_u64.saturating_sub(value)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn augments_sata_health_with_model_aware_counters_and_keeps_native_readings() {
        let mut disk = json!({"media_type":"SSD", "metrics": {
            "temperature_c": {"value":42, "source":"Windows"},
            "predict_failure": {"value":false,"source":"ATA SMART"}
        }});
        let smart = json!({
            "smartctl": {"exit_status": 8}, "device": {"protocol":"ATA"},
            "smart_status": {"passed":false}, "temperature":{"current":38},
            "power_cycle_count":2632, "spare_available":{"current_percent":100},
            "in_smartctl_database": true,
            "ata_smart_attributes":{"table":[
                {"id":5,"name":"Retired_Block_Count","raw":{"value":0}},
                {"id":174,"name":"Unexpect_Power_Loss_Ct","raw":{"value":2101}},
                {"id":230,"name":"Media_Wearout_Indicator","value":100,"raw":{"value":1095225573631_u64}},
                {"id":241,"name":"Lifetime_Writes_GiB","raw":{"value":1866}},
                {"id":242,"name":"Lifetime_Reads_GiB","raw":{"value":2255}}
            ]}
        });
        assert_eq!(merge_readings(&mut disk, &smart), "read");
        assert_eq!(disk["metrics"]["temperature_c"]["value"], 42);
        assert_eq!(disk["metrics"]["predict_failure"]["value"], true);
        assert_eq!(disk["metrics"]["power_cycle_count"]["value"], "2632");
        assert_eq!(disk["metrics"]["estimated_spare_pct"]["value"], 100);
        assert_eq!(disk["metrics"]["retired_blocks"]["value"], "0");
        assert_eq!(disk["metrics"]["unsafe_shutdowns"]["value"], "2101");
        assert_eq!(disk["metrics"]["bytes_written"]["value"], "2003602243584");
        assert_eq!(disk["metrics"]["bytes_read"]["value"], "2421287813120");
        assert!(disk["metrics"]["life_remaining_pct"].is_null());
    }

    #[test]
    fn preserves_nvme_counter_precision_even_if_a_secondary_smart_query_failed() {
        let mut disk = json!({"metrics": {"critical_warning":{"value":0,"source":"NVMe SMART"}}});
        let smart = json!({
            "smartctl": {"exit_status": 4}, "device": {"protocol":"NVMe"},
            "nvme_smart_health_information_log": {
                "critical_warning": 2, "percentage_used": 0,
                "power_cycles": 5, "media_errors": 0,
                "data_units_read_s": "18446744073709551617", "data_units_written": 0
            }
        });
        assert_eq!(merge_readings(&mut disk, &smart), "read");
        assert_eq!(disk["metrics"]["life_remaining_pct"]["value"], 100);
        assert_eq!(
            disk["metrics"]["bytes_read"]["value"],
            "9444732965739290427904000"
        );
        assert_eq!(disk["metrics"]["media_errors"]["value"], "0");
        assert_eq!(disk["metrics"]["critical_warning"]["value"], 2);
        assert!(disk["metrics"]["bytes_written"].is_null());
    }

    #[test]
    fn leaves_ambiguous_ata_attributes_empty_and_reports_a_device_open_failure() {
        let mut disk = json!({"media_type":"SSD", "metrics":{"temperature_c":{"value":42}}});
        let failed =
            json!({"smartctl":{"exit_status":2,"messages":[{"string":"/dev/pd0: access denied"}]}});
        assert_eq!(merge_readings(&mut disk, &failed), "denied");
        let ambiguous = json!({
            "smartctl":{"exit_status":0}, "device":{"protocol":"ATA"},
            "ata_smart_attributes":{"table":[{"name":"Total_LBAs_Written","raw":{"value":1000}}]}
        });
        assert_eq!(merge_readings(&mut disk, &ambiguous), "unavailable");
        assert!(disk["metrics"]["bytes_written"].is_null());
        assert_eq!(disk["metrics"]["temperature_c"]["value"], 42);
    }
}
