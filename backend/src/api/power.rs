use std::time::Duration;

use actix_web::{post, put, web, HttpRequest, HttpResponse};

use crate::models::response::{ApiResponse, PowerActionRequest, PowerModeRequest, SleepRequest};
use crate::api::script::{run_script_request, MaintenanceLock};

#[put("/power/usb-selective-suspend")]
async fn set_usb_selective_suspend(
    req: HttpRequest,
    body: web::Json<PowerActionRequest>,
    lock: MaintenanceLock,
) -> HttpResponse {
    run_action(req, lock, body.into_inner().resolve(), "power/usb-selective-suspend.ps1").await
}

#[put("/power/usb-redirection")]
async fn set_usb_redirection(
    req: HttpRequest,
    body: web::Json<PowerActionRequest>,
    lock: MaintenanceLock,
) -> HttpResponse {
    run_action(req, lock, body.into_inner().resolve(), "power/usb-redirection.ps1").await
}

#[put("/power/sleep")]
async fn set_sleep(
    req: HttpRequest,
    body: web::Json<SleepRequest>,
    lock: MaintenanceLock,
) -> HttpResponse {
    run_action(req, lock, body.into_inner().resolve(), "power/sleep-hibernate.ps1").await
}

async fn run_action(
    req: HttpRequest,
    lock: MaintenanceLock,
    action: Result<&'static str, &'static str>,
    script: &'static str,
) -> HttpResponse {
    let action = match action {
        Ok(action) => action,
        Err(message) => return HttpResponse::BadRequest().json(ApiResponse::<()>::err(message)),
    };
    run_power_script(req, lock, script, vec!["-Action", action]).await
}

#[put("/power/mode")]
async fn set_power_mode(
    req: HttpRequest,
    body: web::Json<PowerModeRequest>,
    lock: MaintenanceLock,
) -> HttpResponse {
    let mode = body.mode.to_ascii_lowercase();
    let mode = match mode.as_str() {
        "high_performance" => "high_performance",
        "balanced" => "balanced",
        "power_saver" => "power_saver",
        _ => return HttpResponse::BadRequest().json(ApiResponse::<()>::err("无效的电源模式")),
    };
    run_power_script(req, lock, "power/power-plan.ps1", vec!["-Mode", mode]).await
}

#[post("/power/rollback")]
async fn rollback_power(req: HttpRequest, lock: MaintenanceLock) -> HttpResponse {
    run_power_script(req, lock, "power/rollback.ps1", vec![]).await
}

async fn run_power_script(
    req: HttpRequest,
    lock: MaintenanceLock,
    script: &'static str,
    args: Vec<&'static str>,
) -> HttpResponse {
    let args = args.into_iter().map(str::to_owned).collect();
    run_script_request(req, lock, script, args, Some(Duration::from_secs(120)), None, None).await
}

pub fn configure(cfg: &mut web::ServiceConfig) {
    cfg.service(set_usb_selective_suspend)
        .service(set_usb_redirection)
        .service(set_sleep)
        .service(set_power_mode)
        .service(rollback_power);
}
