use super::*;
use crate::maintenance::{self, Query, ScriptResult};
use serde_json::{json, Value};
use std::{collections::VecDeque, future::Future, sync::{Arc, Mutex}, time::{Duration, Instant, SystemTime, UNIX_EPOCH}};
use tokio::sync::watch;
use uuid::Uuid;

type ScanResult = Result<Arc<ScanSnapshot>, String>;
type ScanReceiver = watch::Receiver<Option<ScanResult>>;

#[derive(Clone, Default)]
pub struct ScanStore(Arc<Mutex<StoreState>>);

#[derive(Default)]
struct StoreState {
    active: Option<(u16, ScanReceiver)>,
    snapshots: VecDeque<(Instant, Arc<ScanSnapshot>)>,
}

#[derive(Deserialize, Serialize)]
pub struct DumpFile {
    pub kind: String,
    pub name: String,
    pub size_bytes: u64,
    pub modified_at: i64,
    #[serde(skip_serializing)]
    pub path: std::path::PathBuf,
}

pub struct ScanSnapshot {
    pub id: String,
    pub window: Window,
    pub analysis: EventAnalysis,
    pub sources: Vec<Value>,
    pub overview: Value,
    pub changes: Vec<Change>,
    pub dump_type: Value,
    pub dumps: BTreeMap<String, DumpFile>,
}

impl ScanSnapshot {
    pub fn response(&self, days: u16) -> Value {
        json!({
            "scan_id":self.id,"days":days,"window":self.window,"sources":self.sources,
            "overview":self.overview,"current_type":self.dump_type,
            "counts":self.analysis.counts,"buckets":self.analysis.buckets,
            "incidents":self.analysis.incidents,"findings":self.analysis.findings,
            "dumps":self.dumps,"estimated_report_bytes":self.estimated_report_bytes(),
        })
    }

    pub fn estimated_report_bytes(&self) -> u64 {
        let text_bytes: usize = self.analysis.incidents.iter().flat_map(|item| &item.evidence)
            .map(|event| event.message.as_ref().map_or(0, String::len)
                + event.fields.iter().map(|(key,value)| key.len() + value.len()).sum::<usize>()
                + 256).sum();
        (text_bytes as u64).saturating_mul(16)
            .saturating_add((self.overview.to_string().len() as u64).saturating_mul(8))
            .saturating_add(2 * 1024 * 1024)
    }

    #[cfg(test)]
    pub(super) fn fixture() -> Self {
        let window = Window { start: 0, end: 7 };
        Self {
            id: Uuid::new_v4().to_string(), window, analysis: analyze_events(vec![], window, &[window]),
            sources: Vec::new(), overview: json!({}), changes: Vec::new(), dump_type: Value::Null, dumps: BTreeMap::new(),
        }
    }
}

impl ScanStore {
    pub fn get(&self, id: &str) -> Option<Arc<ScanSnapshot>> {
        let mut state = self.0.lock().unwrap();
        state.snapshots.retain(|(time, _)| time.elapsed() < Duration::from_secs(1800));
        state.snapshots.iter().find(|(_, item)| item.id == id).map(|(_, item)| item.clone())
    }

    fn remember(&self, snapshot: Arc<ScanSnapshot>, now: Instant) {
        let mut state = self.0.lock().unwrap();
        state.snapshots.push_front((now, snapshot));
        state.snapshots.truncate(3);
    }

    pub fn start(
        &self, days: u16, work: impl Future<Output = ScanResult> + Send + 'static,
    ) -> Result<ScanReceiver, ()> {
        let mut state = self.0.lock().unwrap();
        if let Some((active_days, receiver)) = &state.active {
            return if *active_days == days { Ok(receiver.clone()) } else { Err(()) };
        }
        let (sender, receiver) = watch::channel(None);
        state.active = Some((days, receiver.clone()));
        let store = self.clone();
        tokio::spawn(async move {
            let result = tokio::spawn(work).await.unwrap_or_else(|_| Err("诊断采集异常退出".into()));
            if let Ok(snapshot) = &result {
                store.remember(snapshot.clone(), Instant::now());
            }
            let mut state = store.0.lock().unwrap();
            state.active = None;
            sender.send_replace(Some(result));
        });
        Ok(receiver)
    }
}

pub async fn receive_scan(mut receiver: ScanReceiver) -> ScanResult {
    receiver.wait_for(Option::is_some).await.map_err(|_| "诊断采集中断".to_owned())?
        .clone().expect("scan result was checked")
}

pub async fn collect(source: &str, script: &str, args: Vec<String>) -> Value {
    let result = maintenance::execute_script(script, &args, Some(Duration::from_secs(90)), None, |_| {}).await;
    collector_data(source, result)
}

pub async fn collect_query(source: &str, query: Query) -> Value {
    collector_data(source, maintenance::query(query, |_| {}).await)
}

fn collector_data(source: &str, result: anyhow::Result<ScriptResult>) -> Value {
    match result {
        Ok(result) if result.success => result.data,
        Ok(result) => json!({"sources":[{"source":source,"status":"failed","detail":result.message}]}),
        Err(error) => json!({"sources":[{"source":source,"status":"failed","detail":error.to_string()}]}),
    }
}

fn records<T: serde::de::DeserializeOwned>(part: &Value, key: &str) -> Result<Vec<T>, String> {
    match part.get(key) {
        Some(value) => serde_json::from_value(value.clone()).map_err(|_| format!("采集结果字段 {key} 格式错误")),
        None => Ok(Vec::new()),
    }
}

fn collected_records<T: serde::de::DeserializeOwned>(
    part: &Value, key: &str, source: &str, label: &str, sources: &mut Vec<Value>,
) -> Vec<T> {
    let Some(payload) = part.get(key) else {
        return Vec::new();
    };
    let mut parsed = Vec::new();
    let detail = match payload.as_array() {
        Some(rows) => {
            parsed.extend(rows.iter().filter_map(|row| T::deserialize(row).ok()));
            let invalid = rows.len() - parsed.len();
            if invalid == 0 {
                return parsed;
            }
            format!("已跳过 {invalid} 条格式异常的{label}记录。")
        }
        None => format!("{label}采集结果格式异常，无法读取该来源的记录。"),
    };
    let status = if parsed.is_empty() { "failed" } else { "partial" };
    if let Some(entry) = sources.iter_mut().find(|entry| entry["source"] == source) {
        entry["status"] = json!(status);
        entry["detail"] = json!(detail);
    } else {
        sources.push(json!({ "source": source, "status": status, "detail": detail }));
    }
    parsed
}

pub async fn scan(days: u16) -> ScanResult {
    let end = SystemTime::now().duration_since(UNIX_EPOCH).map_err(|error| error.to_string())?.as_secs() as i64;
    let window = Window { start: end - i64::from(days) * 86400, end };
    let args = |start: i64, key: &str, value: &str| {
        vec!["-StartUtc".into(),start.to_string(),"-EndUtc".into(),end.to_string(),key.into(),value.into()]
    };
    let mut system_args = args(window.start, "-Channel", "System");
    system_args.extend(["-Days".into(), days.to_string()]);
    let mut application_args = args(window.start, "-Channel", "Application");
    application_args.extend(["-Days".into(), days.to_string()]);
    let (system, application, updates, drivers, overview, dumps, power, hardware) = tokio::join!(
        collect("System", "diagnostic/events.ps1", system_args),
        collect("Application", "diagnostic/events.ps1", application_args),
        collect("update", "diagnostic/changes.ps1", args(window.start - 604800, "-Kind", "update")),
        collect("driver", "diagnostic/changes.ps1", args(window.start - 604800, "-Kind", "driver")),
        collect_query("machine", Query::SystemInfo),
        collect_query("dump", Query::DumpType),
        collect("power", "power/query-status.ps1", vec![]),
        collect_query("hardware", Query::HardwareInfo),
    );
    let mut sources = Vec::<Value>::new();
    for part in [&system,&application,&updates,&drivers,&overview,&dumps,&power,&hardware] {
        sources.extend(records(part, "sources")?);
    }
    let mut events = collected_records(&system, "events", "System", "事件", &mut sources);
    events.extend(collected_records(&application, "events", "Application", "事件", &mut sources));
    let boundaries: Vec<Window> = records(&system, "bucket_boundaries")?;
    let boundaries = if boundaries.is_empty() { records(&application, "bucket_boundaries")? } else { boundaries };
    let mut analysis = analyze_events(events, window, if boundaries.is_empty() { std::slice::from_ref(&window) } else { &boundaries });
    let mut changes = collected_records(&updates, "changes", "update", "变更", &mut sources);
    changes.extend(collected_records(&drivers, "changes", "driver", "变更", &mut sources));
    attach_changes(&mut analysis.findings, &analysis.incidents, &changes);
    if !sources.iter().any(|item| matches!(item["status"].as_str(), Some("read" | "empty" | "limited" | "partial_history" | "partial"))) {
        return Err("诊断数据源均无法读取，请检查访问权限后重试".into());
    }
    let dump_files: Vec<DumpFile> = records(&dumps, "dumps")?;
    Ok(Arc::new(ScanSnapshot {
        id: Uuid::new_v4().to_string(), window, analysis, sources,
        overview: json!({
            "machine": overview["machine"],
            "power": power,
            "hardware": hardware["hardware"],
            "drivers": hardware["drivers"],
            "tool_version": env!("CARGO_PKG_VERSION"),
        }),
        changes, dump_type: dumps["current_type"].clone(),
        dumps: dump_files.into_iter().map(|file| (Uuid::new_v4().to_string(), file)).collect(),
    }))
}

#[cfg(test)]
#[path = "scan_tests.rs"]
mod tests;
