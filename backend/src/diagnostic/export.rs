use super::{scans::{DumpFile, ScanSnapshot}, Window};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use serde_json::{json, Value};
use std::{fs::{self, File, OpenOptions}, io::{self, Write}, path::{Path, PathBuf}, time::UNIX_EPOCH};
use uuid::Uuid;
use zip::{write::SimpleFileOptions, ZipWriter};

#[derive(Debug)]
pub enum ExportError {
    InvalidDump,
    InvalidDirectory,
    NoSpace,
    Write(anyhow::Error),
}

impl From<anyhow::Error> for ExportError {
    fn from(error: anyhow::Error) -> Self { Self::Write(error) }
}

#[derive(Debug, Serialize)]
pub struct ExportResult {
    pub path: PathBuf,
    size_bytes: u64,
    items: Vec<ExportItem>,
}

#[derive(Debug, Serialize)]
struct ExportItem {
    name: String,
    status: &'static str,
    detail: Option<String>,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, Ord, PartialEq, PartialOrd)]
pub enum EventLog {
    System,
    Application,
}

impl EventLog {
    fn channel(self) -> &'static str {
        match self {
            Self::System => "System",
            Self::Application => "Application",
        }
    }
}

struct StagedEventLog {
    directory: PathBuf,
    path: PathBuf,
}

impl StagedEventLog {
    fn new(output_dir: &Path, filename: &str) -> io::Result<Self> {
        let directory = output_dir.join(format!(".adlink-events-{}", Uuid::new_v4()));
        fs::create_dir(&directory)?;
        let path = directory.join(filename);
        Ok(Self { directory, path })
    }
}

impl Drop for StagedEventLog {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.path);
        let _ = fs::remove_dir(&self.directory);
    }
}

#[cfg(windows)]
fn export_event_log(log: EventLog, window: Window, path: &Path) -> anyhow::Result<()> {
    use crate::services::script_executor::{windows_system_directory, CREATE_NO_WINDOW};
    use std::{os::windows::process::CommandExt, process::Command};
    use time::{format_description::well_known::Rfc3339, OffsetDateTime};

    let start = OffsetDateTime::from_unix_timestamp(window.start)?.format(&Rfc3339)?;
    let end = OffsetDateTime::from_unix_timestamp(window.end)?.format(&Rfc3339)?;
    let query = format!("/q:*[System[TimeCreated[@SystemTime >= '{start}' and @SystemTime < '{end}']]]");
    let output = Command::new(windows_system_directory()?.join("wevtutil.exe"))
        .creation_flags(CREATE_NO_WINDOW)
        .args(["epl", log.channel()])
        .arg(path)
        .arg(query)
        .output()?;
    if !output.status.success() {
        let detail = String::from_utf8_lossy(&output.stderr);
        anyhow::bail!("Windows 事件日志导出失败（{}）{}", output.status, detail.trim());
    }
    Ok(())
}

#[cfg(not(windows))]
fn export_event_log(_: EventLog, _: Window, _: &Path) -> anyhow::Result<()> {
    anyhow::bail!("当前平台不支持导出 Windows 事件日志")
}

fn local_path(path: &Path) -> bool {
    #[cfg(windows)]
    {
        use std::path::{Component, Prefix};
        matches!(path.components().next(), Some(Component::Prefix(prefix)) if
            matches!(prefix.kind(), Prefix::Disk(_) | Prefix::VerbatimDisk(_))) && path.is_absolute()
    }
    #[cfg(not(windows))]
    path.is_absolute()
}

fn read_dump(dump: &DumpFile) -> io::Result<File> {
    if !local_path(&dump.path) || !dump.path.extension().is_some_and(|value| value.eq_ignore_ascii_case("dmp")) {
        return Err(io::Error::other("转储路径无效"));
    }
    let metadata = fs::symlink_metadata(&dump.path)?;
    if !metadata.is_file() || metadata.file_type().is_symlink() || !local_path(&dump.path.canonicalize()?) {
        return Err(io::Error::other("转储文件位置已改变"));
    }
    let file = File::open(&dump.path)?;
    let metadata = file.metadata()?;
    let timestamp = metadata.modified()?.duration_since(UNIX_EPOCH).map_err(io::Error::other)?;
    if metadata.len() != dump.size_bytes || timestamp.as_secs() as i64 != dump.modified_at {
        return Err(io::Error::other("转储自扫描以来已更改"));
    }
    Ok(file)
}

#[cfg(windows)]
fn available_space(dir: &Path) -> io::Result<u64> {
    use std::os::windows::ffi::OsStrExt;
    #[link(name = "kernel32")]
    extern "system" {
        fn GetDiskFreeSpaceExW(path: *const u16, available: *mut u64, total: *mut u64, free: *mut u64) -> i32;
    }
    let path: Vec<u16> = dir.as_os_str().encode_wide().chain(Some(0)).collect();
    let mut available = 0;
    // The path is NUL terminated and the output pointer is valid for the call.
    let ok = unsafe { GetDiskFreeSpaceExW(path.as_ptr(), &mut available, std::ptr::null_mut(), std::ptr::null_mut()) };
    if ok == 0 { Err(io::Error::last_os_error()) } else { Ok(available) }
}

#[cfg(not(windows))]
fn available_space(_: &Path) -> io::Result<u64> { Ok(u64::MAX) }

pub fn export_snapshot(
    snapshot: &ScanSnapshot, output_dir: &Path, dump_ids: &[String], event_logs: &[EventLog], emit: impl FnMut(String),
) -> Result<ExportResult, ExportError> {
    export_snapshot_with(snapshot, output_dir, dump_ids, event_logs, emit, export_event_log)
}

fn export_snapshot_with(
    snapshot: &ScanSnapshot,
    output_dir: &Path,
    dump_ids: &[String],
    event_logs: &[EventLog],
    mut emit: impl FnMut(String),
    export_log: impl Fn(EventLog, Window, &Path) -> anyhow::Result<()>,
) -> Result<ExportResult, ExportError> {
    let selected: Vec<_> = dump_ids.iter().collect::<BTreeSet<_>>().into_iter()
        .map(|id| snapshot.dumps.get(id).ok_or(ExportError::InvalidDump)).collect::<Result<_, _>>()?;
    if !local_path(output_dir) || !output_dir.is_dir() {
        return Err(ExportError::InvalidDirectory);
    }
    let directory = output_dir.canonicalize().map_err(|_| ExportError::InvalidDirectory)?;
    if !local_path(&directory) { return Err(ExportError::InvalidDirectory); }

    let mut items = Vec::new();
    let mut files = Vec::new();
    for dump in selected {
        match read_dump(dump) {
            Ok(file) => files.push((dump, file)),
            Err(error) => {
                emit(format!("跳过转储 {}", dump.name));
                items.push(ExportItem { name: dump.name.clone(), status: "skipped", detail: Some(error.to_string()) });
            }
        }
    }
    let report_bytes = snapshot.estimated_report_bytes();
    let estimate = files.iter().fold(report_bytes, |size, (dump, _)| size.saturating_add(dump.size_bytes));
    if available_space(&directory).map_err(anyhow::Error::from)? < estimate { return Err(ExportError::NoSpace); }

    let name = format!("ADLINK-diagnostics-{}", Uuid::new_v4());
    let partial = directory.join(format!("{name}.partial"));
    let path = directory.join(format!("{name}.zip"));
    let output = OpenOptions::new().write(true).create_new(true).open(&partial).map_err(anyhow::Error::from)?;
    let written = (|| -> anyhow::Result<u64> {
        let mut zip = ZipWriter::new(output);
        let options = SimpleFileOptions::default().large_file(true);
        emit("写入系统概况和故障记录".to_owned());
        for (index, (dump, file)) in files.into_iter().enumerate() {
            emit(format!("写入转储 {}", dump.name));
            zip.start_file(format!("dumps/dump-{}.dmp", index + 1), options)?;
            let bytes = io::copy(&mut file.take(dump.size_bytes.saturating_add(1)), &mut zip)?;
            anyhow::ensure!(bytes == dump.size_bytes, "转储在导出时发生变化");
            items.push(ExportItem { name: dump.name.clone(), status: "included", detail: None });
        }
        for log in event_logs.iter().copied().collect::<BTreeSet<_>>() {
            let filename = format!("{}.evtx", log.channel());
            let name = format!("events/{filename}");
            emit(format!("导出 {} 事件日志", log.channel()));
            let staged = (|| -> anyhow::Result<(StagedEventLog, File, u64)> {
                let staged = StagedEventLog::new(&directory, &filename)?;
                export_log(log, snapshot.window, &staged.path)?;
                let file = File::open(&staged.path)?;
                let length = file.metadata()?.len();
                anyhow::ensure!(length > 0, "Windows 事件日志文件为空");
                anyhow::ensure!(available_space(&directory)? >= report_bytes.saturating_add(length), "目标卷可用空间不足");
                Ok((staged, file, length))
            })();
            match staged {
                Ok((_staged, file, length)) => {
                    zip.start_file(&name, options)?;
                    let bytes = io::copy(&mut file.take(length.saturating_add(1)), &mut zip)?;
                    anyhow::ensure!(bytes == length, "事件日志在封包时发生变化");
                    items.push(ExportItem { name, status: "included", detail: None });
                }
                Err(error) => {
                    emit(format!("跳过 {} 事件日志", log.channel()));
                    items.push(ExportItem { name, status: "skipped", detail: Some(error.to_string()) });
                }
            }
        }
        zip.start_file("machine.json", options)?;
        serde_json::to_writer_pretty(&mut zip, &json!({"overview":snapshot.overview,"sources":snapshot.sources,"dump_type":snapshot.dump_type}))?;
        zip.start_file("events.json", options)?;
        serde_json::to_writer_pretty(&mut zip, &json!({"window":snapshot.window,"analysis":snapshot.analysis}))?;
        zip.start_file("changes.json", options)?;
        serde_json::to_writer_pretty(&mut zip, &snapshot.changes)?;
        zip.start_file("report.html", options)?;
        write_report(&mut zip, snapshot, &items)?;
        let file = zip.finish()?;
        file.sync_all()?;
        let size = file.metadata()?.len();
        drop(file);
        fs::rename(&partial, &path)?;
        Ok(size)
    })();
    if written.is_err() { let _ = fs::remove_file(&partial); }
    Ok(ExportResult { path, size_bytes: written?, items })
}

use std::io::Read;

fn escape_html(text: &str) -> String {
    text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
        .replace('"', "&quot;").replace('\'', "&#39;")
}

fn inventory_value(value: &Value) -> String {
    match value {
        Value::Null => "—".into(),
        Value::String(text) if text.is_empty() => "—".into(),
        Value::String(text) => escape_html(text),
        Value::Bool(true) => "是".into(),
        Value::Bool(false) => "否".into(),
        Value::Array(items) => items.iter().filter(|item| !item.is_null()).map(inventory_value).collect::<Vec<_>>().join("<br>"),
        other => escape_html(&other.to_string()),
    }
}

fn write_inventory_table(output: &mut impl Write, title: &str, records: &Value, columns: &[(&str, &str)]) -> io::Result<()> {
    let Some(records) = records.as_array() else {
        return writeln!(output, "<p>{title} · 未采集</p>");
    };
    if records.is_empty() {
        return writeln!(output, "<p>{title} · 无记录</p>");
    }
    writeln!(output, "<details><summary>{title} · {} 条</summary><div class=\"inventory\"><table><tr>", records.len())?;
    for (label, _) in columns {
        write!(output, "<th scope=\"col\">{label}</th>")?;
    }
    writeln!(output, "</tr>")?;
    for record in records {
        write!(output, "<tr>")?;
        for (_, key) in columns {
            write!(output, "<td>{}</td>", inventory_value(&record[key]))?;
        }
        writeln!(output, "</tr>")?;
    }
    writeln!(output, "</table></div></details>")
}

fn write_inventory(output: &mut impl Write, overview: &Value, last_boot: &str) -> io::Result<()> {
    let machine = &overview["machine"];
    let mut build = inventory_value(&machine["build"]);
    if let Some(revision) = machine["build_revision"].as_u64() {
        if !machine["build"].is_null() { build += &format!(".{revision}"); }
    }
    writeln!(output, "<h2>软硬件配置</h2><p>扫描时采集。故障前变更见诊断发现及 changes.json。</p><table>")?;
    for (label, value) in [
        ("制造商", inventory_value(&machine["manufacturer"])),
        ("型号", inventory_value(&machine["model"])),
        ("主板", inventory_value(&machine["board"])),
        ("BIOS", inventory_value(&machine["bios"])),
        ("处理器", inventory_value(&machine["cpu"])),
        ("物理内存（字节）", inventory_value(&machine["memory_bytes"])),
        ("Windows 版本", inventory_value(&machine["windows"])),
        ("Windows 发布版本", inventory_value(&machine["windows_release"])),
        ("Windows 构建号", build),
        ("系统架构", inventory_value(&machine["architecture"])),
        ("上次启动（UTC）", escape_html(last_boot)),
        ("系统盘可用空间（字节）", inventory_value(&machine["disk"]["free_bytes"])),
        ("诊断工具版本", inventory_value(&overview["tool_version"])),
        ("当前电源计划", inventory_value(&overview["power"]["power_plan_raw"])),
    ] {
        writeln!(output, "<tr><th scope=\"row\">{label}</th><td>{value}</td></tr>")?;
    }
    writeln!(output, "</table>")?;
    let hardware = &overview["hardware"];
    write_inventory_table(output, "PCI / PCIe 设备", &hardware["pci_devices"], &[
        ("设备", "Name"), ("类别", "PNPClass"), ("驱动版本", "DriverVersion"), ("实例 ID", "PNPDeviceID"),
        ("硬件 ID", "HardwareID"), ("位置", "LocationInfo"), ("位置路径", "LocationPaths"),
        ("驱动服务", "Service"), ("设备管理器问题代码", "ConfigManagerErrorCode"),
    ])?;
    write_inventory_table(output, "即插即用设备驱动", &overview["drivers"], &[
        ("设备", "name"), ("类别", "device_class"), ("提供商", "provider"), ("版本", "version"),
        ("日期", "date"), ("INF", "inf_name"), ("已签名", "signed"), ("实例 ID", "device_id"),
    ])?;
    write_inventory_table(output, "图形适配器", &hardware["graphics_adapters"], &[
        ("名称", "Name"), ("图形处理器", "VideoProcessor"), ("驱动版本", "DriverVersion"), ("实例 ID", "PNPDeviceID"),
    ])?;
    write_inventory_table(output, "磁盘", &hardware["disks"], &[
        ("型号", "Model"), ("Windows 接口类型", "InterfaceType"), ("容量（字节）", "Size"),
        ("固件版本", "FirmwareRevision"), ("实例 ID", "PNPDeviceID"),
    ])?;
    write_inventory_table(output, "网络适配器", &hardware["network_adapters"], &[
        ("名称", "Name"), ("制造商", "Manufacturer"), ("物理网卡", "PhysicalAdapter"),
        ("已启用", "NetEnabled"), ("实例 ID", "PNPDeviceID"),
    ])?;
    write_inventory_table(output, "内存条", &hardware["memory_modules"], &[
        ("插槽", "DeviceLocator"), ("制造商", "Manufacturer"), ("料号", "PartNumber"), ("容量（字节）", "Capacity"),
        ("配置速度", "ConfiguredClockSpeed"),
    ])
}

fn write_report(output: &mut impl Write, scan: &ScanSnapshot, items: &[ExportItem]) -> io::Result<()> {
    use super::Category;
    let time = |secs| time::OffsetDateTime::from_unix_timestamp(secs).ok().and_then(|date|
        date.format(&time::format_description::well_known::Rfc3339).ok()).unwrap_or_else(|| secs.to_string());
    let label = |category| match category {
        Category::BlueScreen => "蓝屏", Category::UnexpectedShutdown => "异常关机",
        Category::AppCrash => "应用崩溃", Category::GraphicsReset => "显示驱动重置",
        Category::HardwareDriver => "硬件与驱动异常",
    };
    writeln!(output, "<!doctype html><html lang=\"zh-CN\"><meta charset=\"utf-8\"><title>ADLINK 故障诊断</title><style>body{{font:16px system-ui;margin:2rem auto;max-width:72rem;padding:1rem;color:#213047}}table{{border-collapse:collapse}}td,th{{padding:.4rem .7rem;border:1px solid #cbd5e1}}pre{{white-space:pre-wrap;overflow-wrap:anywhere;background:#eef2f7;padding:1rem}}small{{color:#465974}}.inventory{{overflow-x:auto}}td{{overflow-wrap:anywhere}}details{{margin-block:.6rem}}</style><h1>ADLINK 故障诊断</h1><p>{} 至 {}（UTC）</p>", time(scan.window.start), time(scan.window.end))?;
    let last_boot = scan.overview["machine"]["last_boot"].as_i64().map(time).unwrap_or_else(|| "—".into());
    write_inventory(output, &scan.overview, &last_boot)?;
    writeln!(output, "<h2>采集状态</h2><ul>")?;
    for source in &scan.sources {
        let name = escape_html(source["source"].as_str().unwrap_or_default());
        let status = escape_html(source["status"].as_str().unwrap_or_default());
        if let Some(detail) = source["detail"].as_str() {
            writeln!(output, "<li>{name} · {status} · {}</li>", escape_html(detail))?;
        } else {
            writeln!(output, "<li>{name} · {status}</li>")?;
        }
    }
    writeln!(output, "</ul><h2>发生趋势</h2><table><tr><th>起始时间</th><th>结束时间</th>")?;
    for category in scan.analysis.counts.keys() { write!(output, "<th>{}</th>", label(*category))?; }
    writeln!(output, "</tr>")?;
    for bucket in &scan.analysis.buckets {
        write!(output, "<tr><td>{}</td><td>{}</td>", time(bucket.window.start), time(bucket.window.end))?;
        for count in bucket.counts.values() { write!(output, "<td>{count}</td>")?; }
        writeln!(output, "</tr>")?;
    }
    writeln!(output, "</table><h2>诊断发现</h2>")?;
    for finding in &scan.analysis.findings {
        writeln!(output, "<details><summary>{} · {} · {} 次</summary><p>首次 {} · 最近 {}</p>", label(finding.category),
            escape_html(&finding.signature), finding.count, time(finding.first_seen), time(finding.last_seen))?;
        for change in &finding.changes {
            let basis = if change.basis == "component" { "组件匹配" } else { "时间接近" };
            writeln!(output, "<p>{basis} · {} · {}（首次故障前 {} 秒）</p>", time(change.change.time),
                escape_html(&change.change.title), change.seconds_before)?;
        }
        for id in &finding.incident_ids {
            for event in &scan.analysis.incidents[*id - 1].evidence {
                writeln!(output, "<p>{} · {} · 事件 {} · 记录 {}</p><pre>{}</pre>", time(event.recorded_at),
                    escape_html(&event.provider), event.event_id, event.record_id,
                    escape_html(event.message.as_deref().unwrap_or_default()))?;
            }
        }
        writeln!(output, "</details>")?;
    }
    writeln!(output, "<h2>导出附件</h2><ul>")?;
    for item in items {
        let status = if item.status == "included" { "已导出" } else { "已跳过" };
        writeln!(output, "<li>{} · {} {}</li>", escape_html(&item.name), status,
            escape_html(item.detail.as_deref().unwrap_or_default()))?;
    }
    writeln!(output, "</ul></html>")
}

#[cfg(test)]
#[path = "export_tests.rs"]
mod tests;
