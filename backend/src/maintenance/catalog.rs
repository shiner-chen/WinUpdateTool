use super::Query;

#[derive(serde::Serialize)]
pub struct TaskCapability {
    pub id: &'static str,
    pub available: bool,
    pub reason: Option<String>,
}

pub fn task_catalog() -> Vec<TaskCapability> {
    [
        ("driver_update", None),
        ("driver_backup", None),
        ("driver_inventory", Some(Query::DriverList)),
        ("patch_install", None),
        ("patch_backup", None),
        ("patch_installed", Some(Query::InstalledPatches)),
        ("set_high_performance", None),
        ("disable_usb_power_save", None),
        ("disable_usb_redirect", None),
        ("disable_sleep", None),
        ("disable_network_power_save", None),
        ("network_power_status", None),
        ("power_status", Some(Query::PowerStatus)),
        ("firewall_status", None),
        ("enable_firewall", None),
        ("disable_firewall", None),
        ("automatic_updates_status", None),
        ("enable_automatic_updates", None),
        ("disable_automatic_updates", None),
        ("defender_status", None),
        ("enable_defender", None),
        ("disable_defender", None),
        ("set_small_dump", None),
        ("collect_bsod", None),
        ("system_information", Some(Query::SystemInfo)),
        ("hardware_information", None),
        ("dump_type", None),
    ]
    .into_iter()
    .map(|(id, query)| {
        let reason = match query {
            Some(query) => unavailable_reason(query),
            None => Some("此任务尚未接入 CLI".into()),
        };
        TaskCapability {
            id,
            available: reason.is_none(),
            reason,
        }
    })
    .collect()
}

#[cfg(windows)]
fn unavailable_reason(query: Query) -> Option<String> {
    crate::services::script_executor::ScriptExecutor::new()
        .check_available(query.script().0)
        .err()
        .map(|error| error.to_string())
}

#[cfg(not(windows))]
fn unavailable_reason(_: Query) -> Option<String> {
    Some("当前平台尚未接入此任务".into())
}
