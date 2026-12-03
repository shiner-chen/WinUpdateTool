use super::scans::{DumpFile, ScanSnapshot};
use serde::Serialize;
use serde_json::json;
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
    snapshot: &ScanSnapshot, output_dir: &Path, dump_ids: &[String], mut emit: impl FnMut(String),
) -> Result<ExportResult, ExportError> {
    let selected: Vec<_> = dump_ids.iter().collect::<std::collections::BTreeSet<_>>().into_iter()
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
    let estimate = files.iter().fold(snapshot.estimated_report_bytes(), |size, (dump, _)| size.saturating_add(dump.size_bytes));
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

fn write_report(output: &mut impl Write, scan: &ScanSnapshot, items: &[ExportItem]) -> io::Result<()> {
    use super::Category;
    let time = |secs| time::OffsetDateTime::from_unix_timestamp(secs).ok().and_then(|date|
        date.format(&time::format_description::well_known::Rfc3339).ok()).unwrap_or_else(|| secs.to_string());
    let label = |category| match category {
        Category::BlueScreen => "蓝屏", Category::UnexpectedShutdown => "异常关机",
        Category::AppCrash => "应用崩溃", Category::GraphicsReset => "显示驱动重置",
        Category::HardwareDriver => "硬件与驱动异常",
    };
    writeln!(output, "<!doctype html><html lang=\"zh-CN\"><meta charset=\"utf-8\"><title>ADLINK 故障诊断</title><style>body{{font:16px system-ui;margin:2rem auto;max-width:72rem;padding:1rem;color:#213047}}table{{border-collapse:collapse}}td,th{{padding:.4rem .7rem;border:1px solid #cbd5e1}}pre{{white-space:pre-wrap;overflow-wrap:anywhere;background:#eef2f7;padding:1rem}}small{{color:#465974}}</style><h1>ADLINK 故障诊断</h1><p>{} 至 {}（UTC）</p>", time(scan.window.start), time(scan.window.end))?;
    let machine = &scan.overview["machine"];
    writeln!(output, "<h2>系统概况</h2><p>{} · {} · BIOS {}</p>",
        escape_html(machine["model"].as_str().unwrap_or("未知型号")),
        escape_html(machine["windows"].as_str().unwrap_or("未知系统")),
        escape_html(machine["bios"].as_str().unwrap_or("未知")))?;
    writeln!(output, "<h2>采集状态</h2><ul>")?;
    for source in &scan.sources {
        writeln!(output, "<li>{} · {}</li>", escape_html(source["source"].as_str().unwrap_or_default()),
            escape_html(source["status"].as_str().unwrap_or_default()))?;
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
    writeln!(output, "<h2>转储</h2><ul>")?;
    for item in items {
        writeln!(output, "<li>{} · {} {}</li>", escape_html(&item.name), item.status,
            escape_html(item.detail.as_deref().unwrap_or_default()))?;
    }
    writeln!(output, "</ul></html>")
}

#[cfg(test)]
#[path = "export_tests.rs"]
mod tests;
