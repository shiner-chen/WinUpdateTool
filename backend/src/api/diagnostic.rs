use actix_web::{get, post, put, web, HttpRequest, HttpResponse};
use serde::Deserialize;
use serde_json::{json, Value};

use super::script::{is_local_request, run_script_request, MaintenanceLock};
use crate::{diagnostic::{export::EventLog, scans::{self, ScanStore}}, maintenance::Query, models::response::ApiResponse};

#[get("/diagnostic/overview")]
async fn overview(req: HttpRequest) -> HttpResponse {
    if !is_local_request(&req) { return HttpResponse::Forbidden().finish(); }
    let data = scans::collect_query("machine", Query::SystemInfo).await;
    HttpResponse::Ok().json(ApiResponse::ok("系统概况", data))
}

#[get("/diagnostic/hardware")]
async fn hardware(req: HttpRequest) -> HttpResponse {
    if !is_local_request(&req) { return HttpResponse::Forbidden().finish(); }
    let data = scans::collect_query("hardware", Query::HardwareInfo).await;
    HttpResponse::Ok().json(ApiResponse::ok("硬件概况", data))
}

#[get("/diagnostic/dump-type")]
async fn dump_type(req: HttpRequest) -> HttpResponse {
    if !is_local_request(&req) { return HttpResponse::Forbidden().finish(); }
    let mut data = scans::collect_query("dump", Query::DumpType).await;
    if let Some(entries) = data.get_mut("dumps").and_then(Value::as_array_mut) {
        for entry in entries {
            if let Some(fields) = entry.as_object_mut() { fields.remove("path"); }
        }
    }
    HttpResponse::Ok().json(ApiResponse::ok("转储概况", data))
}

#[put("/diagnostic/dump-type")]
async fn set_small_dump(req: HttpRequest, lock: MaintenanceLock) -> HttpResponse {
    run_script_request(req, lock, "diagnostic/set-small-dump.ps1", vec![],
        Some(std::time::Duration::from_secs(30)), None, None).await
}

#[derive(Deserialize)]
struct ScanRequest {
    days: u16,
}

#[post("/diagnostic/scan")]
async fn scan(req: HttpRequest, body: web::Json<ScanRequest>, store: web::Data<ScanStore>) -> HttpResponse {
    if !is_local_request(&req) { return HttpResponse::Forbidden().finish(); }
    let days = body.days;
    if !matches!(days, 7 | 30 | 90) {
        return HttpResponse::BadRequest().json(ApiResponse::<()>::err("请选择最近 7、30 或 90 天"));
    }
    let Ok(receiver) = store.start(days, scans::scan(days)) else {
        return HttpResponse::Conflict().json(json!({"success":false,"error_code":"SCAN_BUSY","message":"其他时间范围正在扫描，请稍后重试"}));
    };
    match scans::receive_scan(receiver).await {
        Ok(snapshot) => HttpResponse::Ok().json(ApiResponse::ok("扫描完成", snapshot.response(days))),
        Err(message) => HttpResponse::InternalServerError().json(ApiResponse::<()>::err(message)),
    }
}

#[derive(Deserialize)]
struct ExportRequest {
    scan_id: String,
    output_path: std::path::PathBuf,
    #[serde(default)]
    dump_ids: Vec<String>,
    #[serde(default)]
    event_logs: Vec<EventLog>,
}

#[post("/diagnostic/export")]
async fn export(
    req: HttpRequest,
    body: web::Json<ExportRequest>,
    store: web::Data<ScanStore>,
    lock: MaintenanceLock,
) -> HttpResponse {
    use crate::diagnostic::export::{export_snapshot, ExportError};
    if !is_local_request(&req) { return HttpResponse::Forbidden().finish(); }
    let Some(snapshot) = store.get(&body.scan_id) else {
        return HttpResponse::NotFound().json(json!({"success":false,"error_code":"SCAN_EXPIRED","message":"扫描已过期，请重新扫描"}));
    };
    if body.dump_ids.iter().any(|id| !snapshot.dumps.contains_key(id)) {
        return HttpResponse::BadRequest().json(json!({"success":false,"error_code":"INVALID_DUMP","message":"转储标识不属于当前扫描"}));
    }
    let Ok(guard) = lock.into_inner().try_lock_owned() else {
        return HttpResponse::Conflict().json(ApiResponse::<()>::err("已有维护操作正在执行，请稍后重试"));
    };
    let body = body.into_inner();
    let (send, receive) = tokio::sync::mpsc::unbounded_channel();
    actix_web::rt::task::spawn_blocking(move || {
        let _guard = guard;
        let emit = |message| { let _ = send.send(json!({"type":"log","message":message})); };
        let (status, result) = match export_snapshot(&snapshot, &body.output_path, &body.dump_ids, &body.event_logs, emit) {
            Ok(result) => (200, json!({"success":true,"message":"诊断包已导出","data":result})),
            Err(error) => {
                let (status, code, message) = match error {
                    ExportError::InvalidDump => (400, "INVALID_DUMP", "转储标识不属于当前扫描".to_owned()),
                    ExportError::InvalidDirectory => (400, "INVALID_DIRECTORY", "请选择已有的 Windows 本地目录".to_owned()),
                    ExportError::NoSpace => (507, "INSUFFICIENT_SPACE", "目标卷可用空间不足".to_owned()),
                    ExportError::Write(error) => (500, "EXPORT_FAILED", format!("导出失败：{error}")),
                };
                (status, json!({"success":false,"error_code":code,"message":message}))
            }
        };
        let _ = send.send(json!({"type":"result","status":status,"result":result}));
    });

    let events = futures_util::stream::unfold(receive, |mut receiver| async {
        let event = receiver.recv().await?;
        Some((Ok::<_, actix_web::Error>(web::Bytes::from(format!("{event}\n"))), receiver))
    });
    HttpResponse::Ok().content_type("application/x-ndjson")
        .insert_header(("Cache-Control", "no-store")).streaming(events)
}

pub fn configure(cfg: &mut web::ServiceConfig) {
    cfg.service(overview).service(hardware).service(dump_type).service(set_small_dump).service(scan).service(export);
}
