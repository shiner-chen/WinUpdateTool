use std::time::Duration;

use actix_web::{get, put, web, HttpRequest, HttpResponse, Responder};
use serde::Deserialize;
use tracing::info;

use super::script::{is_local_request, run_query, run_script_request, MaintenanceLock};

use crate::{maintenance::{self, Query}, models::response::ApiResponse};

/// GET /api/v1/system/status
#[get("/system/status")]
async fn get_status() -> impl Responder {
    info!("查询系统状态");

    match maintenance::query(Query::PowerStatus, |_| {}).await {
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
    let (status, result) = run_query(Query::NetworkPowerStatus).await;
    HttpResponse::build(status).json(result)
}

#[put("/system/network-power")]
async fn disable_network_power(req: HttpRequest, lock: MaintenanceLock) -> HttpResponse {
    run_script_request(req, lock, "system/network-power.ps1", vec!["-Disable".into()],
        Some(Duration::from_secs(60)), None, None).await
}

const CONFIG_SCRIPT: &str = "system/configuration.ps1";
const CONFIG_TIMEOUT: Option<Duration> = Some(Duration::from_secs(45));

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum ConfigurationAction {
    Enable,
    Disable,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ConfigurationRequest {
    action: ConfigurationAction,
}

#[get("/system/{setting:firewall|automatic-updates|defender}")]
async fn query_configuration(req: HttpRequest, setting: web::Path<String>) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    let query = match setting.as_str() {
        "firewall" => Query::FirewallStatus,
        "automatic-updates" => Query::AutomaticUpdatesStatus,
        "defender" => Query::DefenderStatus,
        _ => return HttpResponse::NotFound().finish(),
    };
    let (status, result) = run_query(query).await;
    HttpResponse::build(status)
        .insert_header(("Cache-Control", "no-store"))
        .json(result)
}

#[put("/system/{setting:firewall|automatic-updates|defender}")]
async fn change_configuration(
    req: HttpRequest,
    setting: web::Path<String>,
    body: web::Json<ConfigurationRequest>,
    lock: MaintenanceLock,
) -> HttpResponse {
    let action = match body.into_inner().action {
        ConfigurationAction::Enable => "-Enable",
        ConfigurationAction::Disable => "-Disable",
    };
    let args = vec!["-Setting".into(), setting.into_inner(), action.into()];
    run_script_request(req, lock, CONFIG_SCRIPT, args, CONFIG_TIMEOUT, None, None).await
}

#[get("/system/performance")]
async fn live_performance(req: HttpRequest, process: Option<web::Data<crate::services::monitor_process::MonitorProcess>>) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    #[cfg(windows)]
    {
        let Some(process) = process else { return HttpResponse::ServiceUnavailable().finish(); };
        match actix_web::rt::spawn(async move { crate::maintenance::resource_sample(&process).await })
            .await.map_err(anyhow::Error::from).and_then(|result| result) {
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
async fn monitor(req: HttpRequest, process: Option<web::Data<crate::services::monitor_process::MonitorProcess>>) -> HttpResponse {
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
        #[cfg(windows)]
        if let Some(process) = process.filter(|_| crate::services::monitor_process::sensor_available()) {
            return match crate::maintenance::storage_sample(&process).await {
                Ok(data) => (actix_web::http::StatusCode::OK, ApiResponse::ok("系统监测已采集", data)),
                Err(error) => {
                    tracing::warn!(%error, "系统监测采集失败");
                    (actix_web::http::StatusCode::SERVICE_UNAVAILABLE, ApiResponse::err(error.to_string()))
                }
            };
        }
        run_query(Query::HardwareMonitor).await
    });
    match task.await {
        Ok((status, response)) => HttpResponse::build(status)
            .insert_header(("Cache-Control", "no-store"))
            .json(response),
        _ => HttpResponse::InternalServerError().json(ApiResponse::<()>::err("系统监测采集异常结束")),
    }
}

pub fn configure(cfg: &mut web::ServiceConfig) {
    cfg.service(get_status)
        .service(network_power)
        .service(disable_network_power)
        .service(monitor)
        .service(live_performance)
        .service(query_configuration)
        .service(change_configuration);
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

    #[actix_web::test]
    async fn system_controls_require_local_origin_and_reject_invalid_actions() {
        let app = test::init_service(
            App::new()
                .app_data(web::Data::new(crate::ListeningPort(3000)))
                .app_data(web::Data::new(tokio::sync::Mutex::new(())))
                .configure(configure),
        ).await;
        for path in ["/system/firewall", "/system/automatic-updates", "/system/defender"] {
            let remote = test::TestRequest::get()
                .uri(path)
                .insert_header(("Host", "127.0.0.1:3000"))
                .insert_header(("Origin", "https://example.invalid"))
                .to_request();
            assert_eq!(test::call_service(&app, remote).await.status(), StatusCode::FORBIDDEN);
            let invalid = test::TestRequest::put()
                .uri(path)
                .insert_header(("Host", "127.0.0.1:3000"))
                .insert_header(("Origin", "http://127.0.0.1:3000"))
                .set_json(serde_json::json!({"action": "invalid"}))
                .to_request();
            assert_eq!(test::call_service(&app, invalid).await.status(), StatusCode::BAD_REQUEST);
            let remote_put = test::TestRequest::put()
                .uri(path)
                .insert_header(("Host", "127.0.0.1:3000"))
                .insert_header(("Origin", "https://example.invalid"))
                .set_json(serde_json::json!({"action":"enable"}))
                .to_request();
            assert_eq!(test::call_service(&app, remote_put).await.status(), StatusCode::FORBIDDEN);
        }
    }

    #[actix_web::test]
    async fn configuration_actions_reach_the_local_maintenance_lock() {
        let lock = web::Data::new(tokio::sync::Mutex::new(()));
        let _guard = lock.lock().await;
        let app = test::init_service(
            App::new()
                .app_data(web::Data::new(crate::ListeningPort(3000)))
                .app_data(lock.clone())
                .configure(configure),
        ).await;

        for (origin, expected) in [
            ("http://127.0.0.1:3000", StatusCode::CONFLICT),
            ("https://example.invalid", StatusCode::FORBIDDEN),
        ] {
            for path in ["/system/automatic-updates", "/system/firewall", "/system/defender"] {
                for action in ["enable", "disable"] {
                    let request = test::TestRequest::put()
                        .uri(path)
                        .insert_header(("Host", "127.0.0.1:3000"))
                        .insert_header(("Origin", origin))
                        .set_json(serde_json::json!({"action": action}))
                        .to_request();
                    assert_eq!(
                        test::call_service(&app, request).await.status(),
                        expected,
                        "{action} {path} from {origin}"
                    );
                }
            }
        }
    }
}
