use std::{io, sync::Mutex};

use actix_web::{get, post, put, web, HttpRequest, HttpResponse};
use serde::{Deserialize, Serialize};

use super::{plan::save_json, script::is_local_request};
use crate::{
    models::response::ApiResponse,
    services::local_data::{data_path, read_json, Directories, DirectoryUpdate, SETTINGS},
};
const HISTORY: &str = "task-history.json";
static DIRECTORIES_LOCK: Mutex<()> = Mutex::new(());
static HISTORY_LOCK: Mutex<()> = Mutex::new(());

fn json_result<T: Serialize>(
    result: Result<io::Result<T>, actix_web::error::BlockingError>,
    message: &'static str,
) -> HttpResponse {
    match result {
        Ok(Ok(data)) => HttpResponse::Ok()
            .insert_header(("Cache-Control", "no-store"))
            .json(ApiResponse::ok(message, data)),
        Err(error) => {
            tracing::warn!(%error, "{message}");
            HttpResponse::InternalServerError().json(ApiResponse::<()>::err("无法访问本机维护数据"))
        }
        Ok(Err(error)) => {
            tracing::warn!(%error, "{message}");
            HttpResponse::InternalServerError().json(ApiResponse::<()>::err("无法访问本机维护数据"))
        }
    }
}

#[get("/settings/directories")]
async fn get_directories(req: HttpRequest) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    json_result(
        web::block(|| read_json::<Directories>(SETTINGS)).await,
        "读取目录配置",
    )
}

#[put("/settings/directories")]
async fn put_directories(req: HttpRequest, settings: web::Json<Directories>) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    let settings = settings.into_inner();
    if !settings.valid() {
        return invalid_directory();
    }
    json_result(
        web::block(move || {
            let _guard = DIRECTORIES_LOCK.lock().unwrap_or_else(|error| error.into_inner());
            save_json(&data_path(SETTINGS)?, &settings)?;
            Ok(settings)
        })
        .await,
        "目录配置已保存",
    )
}

fn invalid_directory() -> HttpResponse {
    HttpResponse::BadRequest().json(ApiResponse::<()>::err("请输入有效的 Windows 绝对目录"))
}

#[post("/settings/directories")]
async fn update_directory(req: HttpRequest, update: web::Json<DirectoryUpdate>) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    let update = update.into_inner();
    let result = web::block(move || {
        let _guard = DIRECTORIES_LOCK.lock().unwrap_or_else(|error| error.into_inner());
        let mut settings = read_json::<Directories>(SETTINGS)?;
        update.apply(&mut settings);
        if !settings.valid() {
            return Ok(None);
        }
        save_json(&data_path(SETTINGS)?, &settings)?;
        Ok(Some(settings))
    }).await;
    match result {
        Ok(Ok(None)) => invalid_directory(),
        result => json_result(result, "目录配置已保存"),
    }
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Run {
    source: RunSource,
    started_at: u64,
    log: Vec<LogEntry>,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
enum RunSource {
    DefaultPlan,
    SelectedTasks,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct LogEntry {
    text: String,
    level: LogLevel,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
enum LogLevel {
    Info,
    Success,
    Warning,
    Error,
}

#[get("/history")]
async fn history(req: HttpRequest) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    json_result(
        web::block(|| read_json::<Vec<Run>>(HISTORY)).await,
        "读取任务记录",
    )
}

#[post("/history")]
async fn record(req: HttpRequest, body: web::Json<Run>) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    let run = body.into_inner();
    if run.log.is_empty()
        || run.log.len() > 1000
        || run.log.iter().any(|entry| entry.text.len() > 8192)
    {
        return HttpResponse::BadRequest().json(ApiResponse::<()>::err("任务记录格式无效"));
    }
    json_result(
        web::block(move || {
            let _guard = HISTORY_LOCK
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            let mut entries = read_json::<Vec<Run>>(HISTORY)?;
            entries.insert(0, run);
            entries.truncate(100);
            while entries.len() > 1 && serde_json::to_vec(&entries)?.len() > 2_000_000 {
                entries.pop();
            }
            save_json(&data_path(HISTORY)?, &entries)
        })
        .await,
        "任务记录已保存",
    )
}

pub fn configure(cfg: &mut web::ServiceConfig) {
    cfg.service(get_directories)
        .service(put_directories)
        .service(update_directory)
        .service(history)
        .service(record);
}
