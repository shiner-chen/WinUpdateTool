use actix_web::{http::StatusCode, web, HttpRequest, HttpResponse};
use serde_json::{json, Value};

use super::script::is_local_request;
use crate::{models::response::ApiResponse, services::monitor_process::MonitorProcess};

pub(crate) struct StressProcess(MonitorProcess);

impl StressProcess {
    pub(crate) fn new(port: u16) -> Self {
        Self(MonitorProcess::stress(port))
    }

    pub(crate) async fn shutdown(&self) {
        self.0.shutdown().await;
    }
}

async fn call(
    request: HttpRequest,
    process: web::Data<StressProcess>,
    action: &'static str,
    args: Value,
    mutation: bool,
) -> HttpResponse {
    if !is_local_request(&request) || (mutation && !request.headers().contains_key("origin")) {
        return HttpResponse::Forbidden().finish();
    }
    if !args.is_object() {
        return HttpResponse::BadRequest().json(ApiResponse::<()>::err("压力测试参数必须为对象"));
    }
    let reply = actix_web::rt::spawn(async move { process.0.request(action, args).await }).await;
    match reply {
        Ok(Ok(reply)) if reply.ok => HttpResponse::Ok()
            .insert_header(("Cache-Control", "no-store"))
            .json(ApiResponse::ok(
                "压力测试",
                reply.data.unwrap_or(Value::Null),
            )),
        Ok(Ok(reply)) => {
            let code = reply
                .error
                .as_ref()
                .and_then(|error| error.get("code"))
                .and_then(Value::as_str)
                .unwrap_or("failed");
            let status = match code {
                "busy" | "stale_plan" => StatusCode::CONFLICT,
                "denied" => StatusCode::FORBIDDEN,
                _ => StatusCode::BAD_REQUEST,
            };
            HttpResponse::build(status)
                .json(json!({ "success": false, "message": reply.message(), "error_code": code }))
        }
        Ok(Err(error)) => {
            tracing::warn!(action, error = %format!("{error:#}"), "压力测试控制器请求失败");
            HttpResponse::ServiceUnavailable().json(ApiResponse::<()>::err(format!(
                "压力测试控制器请求失败。{error}"
            )))
        }
        Err(error) => {
            tracing::error!(action, %error, "压力测试请求任务异常退出");
            HttpResponse::ServiceUnavailable().json(ApiResponse::<()>::err("压力测试请求异常退出"))
        }
    }
}

pub(crate) fn configure(config: &mut web::ServiceConfig) {
    let mut scope = web::scope("/stress").app_data(web::JsonConfig::default().limit(16_384));
    for action in ["capabilities", "current", "history"] {
        scope = scope.route(
            &format!("/{action}"),
            web::get().to(move |req, process| call(req, process, action, json!({}), false)),
        );
    }
    for action in ["preview", "start", "skip", "stop", "report", "export", "details", "open-report-directory"] {
        scope = scope.route(
            &format!("/{action}"),
            web::post().to(move |req, process, args: web::Json<Value>| {
                call(req, process, action, args.into_inner(), true)
            }),
        );
    }
    config.service(scope);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::web::ListeningPort;
    use actix_web::{test, App};

    #[actix_web::test]
    async fn stress_post_requires_local_origin() {
        let app = test::init_service(
            App::new()
                .app_data(web::Data::new(StressProcess::new(3000)))
                .app_data(web::Data::new(ListeningPort(3000)))
                .configure(configure),
        )
        .await;
        for origin in [None, Some("http://example.test")] {
            let mut req = test::TestRequest::post()
                .uri("/stress/start")
                .insert_header(("host", "127.0.0.1:3000"))
                .set_json(json!({}));
            if let Some(origin) = origin {
                req = req.insert_header(("origin", origin));
            }
            assert_eq!(
                test::call_service(&app, req.to_request()).await.status(),
                StatusCode::FORBIDDEN
            );
        }
    }
}
