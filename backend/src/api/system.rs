use actix_web::{get, web, HttpResponse, Responder};
use tracing::info;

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

pub fn configure(cfg: &mut web::ServiceConfig) {
    cfg.service(get_status);
}
