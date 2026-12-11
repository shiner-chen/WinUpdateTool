#[cfg(any(windows, feature = "web"))]
use std::time::Duration;

#[cfg(windows)]
mod performance;
#[cfg(any(windows, feature = "web"))]
mod storage_health;
#[cfg(windows)]
mod smartctl;

#[cfg(windows)]
use crate::services::monitor_process::MonitorProcess;

#[cfg(windows)]
#[derive(Default)]
pub struct ResourceMonitor {
    process: MonitorProcess,
}

#[cfg(windows)]
impl ResourceMonitor {
    pub async fn sample(&self) -> anyhow::Result<serde_json::Value> {
        resource_sample(&self.process).await
    }

    pub async fn shutdown(&self) {
        self.process.shutdown().await;
    }
}

#[cfg(windows)]
pub(crate) async fn resource_sample(process: &MonitorProcess) -> anyhow::Result<serde_json::Value> {
    if crate::services::monitor_process::sensor_available() {
        let reply = process.request("resources", serde_json::json!({})).await?;
        if !reply.ok {
            anyhow::bail!("{}", reply.message());
        }
        return reply.data.filter(|value| !value.is_null()).ok_or_else(|| anyhow::anyhow!("资源计数器正在预热"));
    }
    // Packages without the optional collector still support the original resource APIs.
    let sample = tokio::task::spawn_blocking(performance::sample).await?;
    Ok(serde_json::to_value(sample)?)
}

#[cfg(windows)]
pub(crate) async fn storage_sample(process: &MonitorProcess) -> anyhow::Result<serde_json::Value> {
    let collect = async {
        loop {
            let reply = process.request("storage", serde_json::json!({"wait": false})).await?;
            if !reply.ok {
                anyhow::bail!("{}", reply.message());
            }
            if let Some(data) = reply.data.filter(|value| !value.is_null()) {
                return Ok(data);
            }
            tokio::time::sleep(Duration::from_millis(300)).await;
        }
    };
    tokio::time::timeout(Duration::from_secs(48), collect).await?
}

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
    #[cfg(windows)]
    if matches!(query, Query::HardwareMonitor) && crate::services::monitor_process::sensor_available() {
        let process = MonitorProcess::default();
        let result = storage_sample(&process).await;
        process.shutdown().await;
        return result.map(|data| ScriptResult {
            success: true, message: "系统监测已采集".into(), data, timestamp: String::new(), error_code: None,
        });
    }
    legacy_query(query, log).await
}

pub(crate) async fn legacy_query(query: Query, log: impl FnMut(String)) -> anyhow::Result<ScriptResult> {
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
