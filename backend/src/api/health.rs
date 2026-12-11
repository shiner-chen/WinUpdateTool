use std::{sync::LazyLock, time::Duration};

use actix_web::{get, post, web, HttpRequest, HttpResponse};
use serde::Deserialize;
use tokio::sync::Mutex;
use uuid::Uuid;

use super::script::{is_local_request, run_script, run_script_request, MaintenanceLock};
use crate::models::response::ApiResponse;

const CHECK_SCRIPT: &str = "health/check.ps1";
static CHECK_LOCK: LazyLock<MaintenanceLock> = LazyLock::new(|| web::Data::new(Mutex::new(())));

#[derive(Deserialize)]
struct RunOptions {
    #[serde(default)]
    auto_export: bool,
}

#[post("/health/run")]
async fn start(req: HttpRequest, options: web::Json<RunOptions>) -> HttpResponse {
    let args = if options.auto_export {
        vec!["-AutoExport".into()]
    } else {
        vec![]
    };
    run_script_request(
        req,
        CHECK_LOCK.clone(),
        CHECK_SCRIPT,
        args,
        Some(Duration::from_secs(330)),
        None,
        None,
    )
    .await
}

async fn state(req: HttpRequest, action: &str) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    let (status, result) = run_script(
        CHECK_SCRIPT,
        vec!["-Action".into(), action.into()],
        Some(Duration::from_secs(10)),
        |_| {},
    )
    .await;
    HttpResponse::build(status)
        .insert_header(("Cache-Control", "no-store"))
        .json(result)
}

#[get("/health/run/current")]
async fn current(req: HttpRequest) -> HttpResponse {
    state(req, "Current").await
}

#[get("/health/settings")]
async fn settings(req: HttpRequest) -> HttpResponse {
    state(req, "GetSettings").await
}

#[post("/health/settings")]
async fn set_settings(req: HttpRequest, options: web::Json<RunOptions>) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    let mut args = vec!["-Action".into(), "SetSettings".into()];
    if options.auto_export {
        args.push("-AutoExport".into());
    }
    let (status, result) =
        run_script(CHECK_SCRIPT, args, Some(Duration::from_secs(10)), |_| {}).await;
    HttpResponse::build(status).json(result)
}

#[get("/health/sensors")]
async fn sensors(req: HttpRequest) -> HttpResponse {
    state(req, "SensorStatus").await
}

#[post("/health/sensors/install")]
async fn install(req: HttpRequest, lock: MaintenanceLock) -> HttpResponse {
    if !req.headers().contains_key("origin") {
        return HttpResponse::Forbidden().finish();
    }
    run_script_request(
        req,
        lock,
        CHECK_SCRIPT,
        vec!["-Action".into(), "InstallSensor".into()],
        Some(Duration::from_secs(180)),
        None,
        None,
    )
    .await
}

#[derive(Deserialize)]
struct ReportOptions {
    format: String,
}

#[get("/health/report/{run_id}")]
async fn report(
    req: HttpRequest,
    id: web::Path<Uuid>,
    options: web::Query<ReportOptions>,
) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    let format = options.format.as_str();
    let media = match format {
        "html" => "text/html; charset=utf-8",
        "txt" => "text/plain; charset=utf-8",
        "json" => "application/json; charset=utf-8",
        _ => return HttpResponse::BadRequest().json(ApiResponse::<()>::err("报告格式无效")),
    };
    let (status, result) = run_script(
        "health/export.ps1",
        vec![
            "-RunId".into(),
            id.to_string(),
            "-Format".into(),
            format.into(),
        ],
        Some(Duration::from_secs(15)),
        |_| {},
    )
    .await;
    if !result.success {
        return HttpResponse::build(status).json(result);
    }
    let Some(content) = result
        .data
        .as_ref()
        .and_then(|data| data["content"].as_str())
    else {
        return HttpResponse::InternalServerError().finish();
    };
    HttpResponse::Ok()
        .content_type(media)
        .insert_header((
            "Content-Disposition",
            format!("attachment; filename=\"Adlink-Health-{id}.{format}\""),
        ))
        .insert_header(("Cache-Control", "no-store"))
        .body(content.to_owned())
}

#[post("/health/report/{run_id}/export")]
async fn export_report(
    req: HttpRequest,
    id: web::Path<Uuid>,
    options: web::Json<ReportOptions>,
) -> HttpResponse {
    let format = options.format.as_str();
    if !matches!(format, "html" | "txt" | "json") {
        return HttpResponse::BadRequest().json(ApiResponse::<()>::err("报告格式无效"));
    }
    report_action(
        req,
        vec![
            "-RunId".into(),
            id.to_string(),
            "-Format".into(),
            format.into(),
            "-Save".into(),
        ],
    )
    .await
}

#[post("/health/open-report-directory")]
async fn open_report_directory(req: HttpRequest) -> HttpResponse {
    report_action(req, vec!["-OpenDirectory".into()]).await
}

async fn report_action(req: HttpRequest, args: Vec<String>) -> HttpResponse {
    if !is_local_request(&req) || !req.headers().contains_key("origin") {
        return HttpResponse::Forbidden().json(ApiResponse::<()>::err("报告操作只接受本机界面的请求"));
    }
    let (status, result) = run_script("health/export.ps1", args, Some(Duration::from_secs(15)), |_| {}).await;
    HttpResponse::build(status).json(result)
}

pub fn configure(cfg: &mut web::ServiceConfig) {
    cfg.service(start)
        .service(current)
        .service(settings)
        .service(set_settings)
        .service(sensors)
        .service(install)
        .service(report)
        .service(export_report)
        .service(open_report_directory);
}
