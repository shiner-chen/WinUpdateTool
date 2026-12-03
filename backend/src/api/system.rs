use std::time::Duration;

use actix_web::{get, web, HttpRequest, HttpResponse, Responder};
use tracing::info;

use super::script::{is_local_request, run_script};

use crate::models::response::ApiResponse;
use crate::services::script_executor::ScriptExecutor;

/// GET /api/v1/system/status
#[get("/system/status")]
async fn get_status() -> impl Responder {
    info!("查询系统状态");

    let executor = ScriptExecutor::new();
    match executor.execute("power/query-status.ps1", &[]) {
        Ok(result) if result.success => {
            HttpResponse::Ok().json(ApiResponse::ok("系统状态查询成功", result.data))
        }
        Ok(result) => {
            HttpResponse::InternalServerError().json(ApiResponse::<()>::err(result.message))
        }
        Err(e) => {
            tracing::error!("查询系统状态失败: {}", e);
            HttpResponse::InternalServerError()
                .json(ApiResponse::<()>::err(format!("查询失败: {}", e)))
        }
    }
}

#[get("/system/network-power")]
async fn network_power(req: HttpRequest) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    let (status, result) = run_script(
        "system/network-power.ps1",
        vec![],
        Some(Duration::from_secs(30)),
        |_| {},
    )
    .await;
    HttpResponse::build(status).json(result)
}

mod storage_health;
#[cfg(windows)]
mod performance;

#[get("/system/performance")]
async fn live_performance(req: HttpRequest) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    #[cfg(windows)]
    {
        match web::block(performance::sample).await {
            Ok(data) => HttpResponse::Ok()
                .insert_header(("Cache-Control", "no-store"))
                .json(ApiResponse::ok("已采集实时资源", data)),
            Err(error) => {
                tracing::warn!(%error, "实时资源采集失败");
                HttpResponse::InternalServerError().json(ApiResponse::<()>::err("实时资源采集失败"))
            }
        }
    }
    #[cfg(not(windows))]
    HttpResponse::NotImplemented().json(ApiResponse::<()>::err("实时资源监测需要 Windows"))
}

#[get("/system/monitor")]
async fn monitor(req: HttpRequest) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    static COLLECTOR: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    let Ok(guard) = COLLECTOR.try_lock() else {
        return HttpResponse::Conflict().json(ApiResponse::<()>::err("正在采集系统监测数据，请稍后刷新"));
    };

    // Keep the guard alive if the client leaves while Windows is still collecting data.
    let task = actix_web::rt::spawn(async move {
        let _guard = guard;
        let (status, mut response) = run_script(
            "system/monitor.ps1",
            vec![],
            Some(Duration::from_secs(45)),
            |_| {},
        )
        .await;
        if let Some(data) = response.data.as_mut() {
            if let Some(disks) = data.get_mut("disks").and_then(serde_json::Value::as_array_mut) {
                let input = std::mem::take(disks);
                *disks = web::block(move || storage_health::enrich_nvme(input)).await?;
            }
            data["sampled_at"] = serde_json::json!(time::OffsetDateTime::now_utc().unix_timestamp());
        }
        Ok::<_, actix_web::error::BlockingError>((status, response))
    });
    match task.await {
        Ok(Ok((status, response))) => HttpResponse::build(status)
            .insert_header(("Cache-Control", "no-store"))
            .json(response),
        _ => HttpResponse::InternalServerError().json(ApiResponse::<()>::err("系统监测采集异常结束")),
    }
}

pub fn configure(cfg: &mut web::ServiceConfig) {
    cfg.service(get_status).service(network_power).service(monitor).service(live_performance);
}

#[cfg(test)]
mod tests {
    use actix_web::{http::StatusCode, test, App};

    use super::*;

    #[actix_web::test]
    async fn monitoring_endpoints_reject_requests_with_an_external_origin() {
        let app = test::init_service(
            App::new()
                .app_data(web::Data::new(crate::ListeningPort(3000)))
                .configure(configure),
        ).await;
        for path in ["/system/monitor", "/system/performance"] {
            let request = test::TestRequest::get()
                .uri(path)
                .insert_header(("Host", "127.0.0.1:3000"))
                .insert_header(("Origin", "http://example.com"))
                .to_request();
            let response = test::call_service(&app, request).await;
            assert_eq!(response.status(), StatusCode::FORBIDDEN, "{path}");
        }
    }
}
