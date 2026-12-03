use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

mod changes;
mod events;
pub mod scans;
pub use changes::attach_changes;
pub use events::analyze_events;

#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
pub struct Window {
    pub start: i64,
    pub end: i64,
}

impl Window {
    fn contains(self, time: i64) -> bool {
        (self.start..self.end).contains(&time)
    }
}

#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Category {
    BlueScreen,
    UnexpectedShutdown,
    HardwareDriver,
    GraphicsReset,
    AppCrash,
}

impl Category {
    fn counts() -> BTreeMap<Self, usize> {
        [Self::BlueScreen, Self::UnexpectedShutdown, Self::HardwareDriver, Self::GraphicsReset, Self::AppCrash]
            .into_iter().map(|category| (category, 0)).collect()
    }
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct RawEvent {
    pub channel: String,
    pub provider: String,
    pub event_id: u32,
    pub record_id: u64,
    pub recorded_at: i64,
    pub occurred_at: Option<i64>,
    pub boot_key: Option<String>,
    pub report_id: Option<String>,
    #[serde(default)]
    pub fields: BTreeMap<String, String>,
    pub message: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct Incident {
    pub id: usize,
    pub category: Category,
    pub time: i64,
    pub time_basis: &'static str,
    pub signature: String,
    pub evidence: Vec<RawEvent>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Change {
    pub kind: String,
    pub time: i64,
    pub title: String,
    pub kb: Option<String>,
    pub inf: Option<String>,
    pub version: Option<String>,
    pub component_id: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct RelatedChange {
    pub change: Change,
    pub basis: &'static str,
    pub seconds_before: i64,
}

#[derive(Debug, Serialize)]
pub struct Finding {
    pub category: Category,
    pub signature: String,
    pub first_seen: i64,
    pub last_seen: i64,
    pub count: usize,
    pub incident_ids: Vec<usize>,
    pub changes: Vec<RelatedChange>,
}

#[derive(Debug, Serialize)]
pub struct Bucket {
    pub window: Window,
    pub counts: BTreeMap<Category, usize>,
}

#[derive(Debug, Serialize)]
pub struct EventAnalysis {
    pub counts: BTreeMap<Category, usize>,
    pub buckets: Vec<Bucket>,
    pub incidents: Vec<Incident>,
    pub findings: Vec<Finding>,
}

#[cfg(test)]
mod tests;
pub mod export;
