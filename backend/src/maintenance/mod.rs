#[cfg(any(windows, feature = "web"))]
use std::time::Duration;

#[cfg(windows)]
mod performance;
#[cfg(any(windows, feature = "web"))]
mod storage_health;
#[cfg(windows)]
mod smartctl;

#[cfg(windows)]
pub use performance::{sample as sample_resources, Sample as ResourceSample};

#[cfg(any(windows, feature = "web"))]
pub use crate::models::response::ScriptResult;

#[derive(Clone, Copy)]
pub enum Query {
    SystemInfo,
    HardwareInfo,
    HardwareMonitor,
    DriverList,
    InstalledPatches,
    AvailablePatches,
    PowerStatus,
    NetworkPowerStatus,
    FirewallStatus,
    AutomaticUpdatesStatus,
    DefenderStatus,
    DumpType,
}

impl Query {
    #[cfg(any(windows, feature = "web"))]
    fn script(self) -> (&'static str, Vec<String>, Option<Duration>) {
        let (path, args, seconds) = match self {
            Self::SystemInfo => ("diagnostic/overview.ps1", vec![], 90),
            Self::HardwareInfo => ("diagnostic/hardware.ps1", vec![], 90),
            Self::HardwareMonitor => ("system/monitor.ps1", vec![], 45),
            Self::DriverList => ("driver/driver-list.ps1", vec![], 120),
            Self::InstalledPatches => ("patch/query-installed.ps1", vec![], 600),
            Self::AvailablePatches => ("patch/query-available.ps1", vec![], 600),
            Self::PowerStatus => ("power/query-status.ps1", vec![], 30),
            Self::NetworkPowerStatus => ("system/network-power.ps1", vec![], 30),
            Self::FirewallStatus => ("system/configuration.ps1", vec!["-Setting", "firewall"], 45),
            Self::AutomaticUpdatesStatus => (
                "system/configuration.ps1",
                vec!["-Setting", "automatic-updates"],
                45,
            ),
            Self::DefenderStatus => ("system/configuration.ps1", vec!["-Setting", "defender"], 45),
            Self::DumpType => ("diagnostic/dump-inventory.ps1", vec![], 90),
        };
        (
            path,
            args.into_iter().map(str::to_owned).collect(),
            Some(Duration::from_secs(seconds)),
        )
    }
}

#[cfg(any(windows, feature = "web"))]
pub(crate) async fn execute_script(
    script: &str,
    args: &[String],
    timeout: Option<Duration>,
    input: Option<String>,
    log: impl FnMut(String),
) -> anyhow::Result<ScriptResult> {
    let args = args.iter().map(String::as_str).collect::<Vec<_>>();
    crate::services::script_executor::ScriptExecutor::new()
        .execute_with_logs(script, &args, timeout, input, log)
        .await
}

#[cfg(any(windows, feature = "web"))]
async fn enrich_hardware(data: &mut serde_json::Value) -> anyhow::Result<()> {
    if let Some(disks) = data
        .get_mut("disks")
        .and_then(serde_json::Value::as_array_mut)
    {
        let input = std::mem::take(disks);
        *disks = tokio::task::spawn_blocking(move || storage_health::enrich_nvme(input)).await?;
        #[cfg(windows)]
        smartctl::enrich(disks).await;
    }
    if let Some(object) = data.as_object_mut() {
        object.insert(
            "sampled_at".into(),
            time::OffsetDateTime::now_utc().unix_timestamp().into(),
        );
    }
    Ok(())
}

#[cfg(any(feature = "web", all(windows, feature = "cli")))]
pub async fn query(query: Query, log: impl FnMut(String)) -> anyhow::Result<ScriptResult> {
    let (script, args, timeout) = query.script();
    let mut result = execute_script(script, &args, timeout, None, log).await?;
    if result.success && matches!(query, Query::HardwareMonitor) {
        enrich_hardware(&mut result.data).await?;
    }
    Ok(result)
}

#[cfg(feature = "cli")]
pub use catalog::task_catalog;
#[cfg(feature = "cli")]
mod catalog;
