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

pub fn configure(cfg: &mut web::ServiceConfig) {
    cfg.service(get_status).service(network_power);
}
