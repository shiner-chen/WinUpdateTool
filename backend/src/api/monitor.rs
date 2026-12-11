use actix_web::{get, post, web, HttpRequest, HttpResponse};
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::io::AsyncReadExt;
use uuid::Uuid;

use super::script::is_local_request;
use crate::{
    models::response::ApiResponse,
    services::monitor_process::{MonitorProcess, Reply},
};

#[derive(Deserialize)]
struct Window {
    window: Option<String>,
    history: Option<bool>,
}

#[get("/monitor/snapshot")]
async fn snapshot(
    req: HttpRequest,
    process: web::Data<MonitorProcess>,
    query: web::Query<Window>,
) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    let window = query.window.as_deref().unwrap_or("live");
    if !matches!(window, "live" | "capture") {
        return HttpResponse::BadRequest().json(ApiResponse::<()>::err("无效的监测时间范围"));
    }
    reply(
        call(
            process,
            "snapshot",
            json!({"window": window, "history": query.history.unwrap_or(true)}),
        )
        .await,
    )
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct MonitorCommand {
    action: String,
    #[serde(default = "empty_args")]
    args: Value,
}

fn empty_args() -> Value {
    json!({})
}

#[post("/monitor/commands")]
async fn commands(
    req: HttpRequest,
    process: web::Data<MonitorProcess>,
    body: web::Json<MonitorCommand>,
) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    let action = match body.action.as_str() {
        "consumer.renew" => "consumer.renew",
        "consumer.release" => "consumer.release",
        "refresh" => "refresh",
        "capture.start" => "capture.start",
        "capture.stop" => "capture.stop",
        "capture.export" => "capture.export",
        "overlay.preferences.get" => "overlay.preferences.get",
        "overlay.preferences.set" => "overlay.preferences.set",
        "fps.targets" => "fps.targets",
        "fps.configure" => "fps.configure",
        _ => return HttpResponse::BadRequest().json(ApiResponse::<()>::err("无效的监测操作")),
    };
    if !body.args.is_object() {
        return HttpResponse::BadRequest().json(ApiResponse::<()>::err("监测参数必须为对象"));
    }
    reply(call(process, action, body.into_inner().args).await)
}

async fn call(
    process: web::Data<MonitorProcess>,
    action: &'static str,
    args: Value,
) -> anyhow::Result<Reply> {
    // Let the request finish after a WebView disconnect so the reply cannot be
    // consumed by the following request.
    actix_web::rt::spawn(async move { process.request(action, args).await }).await?
}

fn reply(result: anyhow::Result<Reply>) -> HttpResponse {
    match result {
        Ok(response) if response.ok => HttpResponse::Ok()
            .insert_header(("Cache-Control", "no-store"))
            .json(ApiResponse::ok(
                "系统监测",
                response.data.unwrap_or(Value::Null),
            )),
        Ok(response) => HttpResponse::BadRequest().json(ApiResponse::<()>::err(response.message())),
        Err(error) => {
            tracing::warn!(%error, "系统监测采集器不可用");
            HttpResponse::ServiceUnavailable().json(ApiResponse::<()>::err(error.to_string()))
        }
    }
}

#[derive(Deserialize)]
struct ReportFormat {
    format: String,
}

#[get("/monitor/report/{id}")]
async fn report(
    req: HttpRequest,
    process: web::Data<MonitorProcess>,
    id: web::Path<Uuid>,
    query: web::Query<ReportFormat>,
) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    let (format, content_type) = match query.format.as_str() {
        "html" => ("html", "text/html; charset=utf-8"),
        "csv" => ("csv", "text/csv; charset=utf-8"),
        "frames.csv" | "frames-csv" => ("frames.csv", "text/csv; charset=utf-8"),
        _ => return HttpResponse::BadRequest().json(ApiResponse::<()>::err("无效的监测报告格式")),
    };
    let id = id.simple().to_string();
    let response = match call(
        process,
        "capture.report",
        json!({"id": id, "format": format}),
    )
    .await
    {
        Ok(response) if response.ok => response,
        Ok(response) => {
            return HttpResponse::NotFound().json(ApiResponse::<()>::err(response.message()))
        }
        Err(error) => return reply(Err(error)),
    };
    let filename = format!("monitor-{id}.{format}");
    let path = response
        .data
        .as_ref()
        .and_then(|value| value.get("path"))
        .and_then(Value::as_str)
        .map(std::path::Path::new);
    let Some(path) = path.filter(|path| {
        path.is_absolute()
            && path
                .file_name()
                .is_some_and(|name| name == filename.as_str())
    }) else {
        return HttpResponse::InternalServerError().finish();
    };
    let Ok(file) = tokio::fs::File::open(path).await else {
        return HttpResponse::NotFound().finish();
    };
    let stream = futures_util::stream::try_unfold(file, |mut file| async {
        let mut bytes = vec![0; 64 * 1024];
        let length = file.read(&mut bytes).await?;
        bytes.truncate(length);
        Ok::<_, std::io::Error>((length > 0).then(|| (web::Bytes::from(bytes), file)))
    });
    HttpResponse::Ok()
        .content_type(content_type)
        .insert_header((
            "Content-Disposition",
            format!("attachment; filename=\"{filename}\""),
        ))
        .insert_header(("Cache-Control", "no-store"))
        .insert_header(("X-Content-Type-Options", "nosniff"))
        .insert_header(("Content-Security-Policy", "sandbox; default-src 'none'; style-src 'unsafe-inline'"))
        .streaming(stream)
}

pub(crate) fn configure(cfg: &mut web::ServiceConfig) {
    cfg.service(snapshot).service(commands).service(report);
}

#[cfg(test)]
mod tests {
    use actix_web::{http::StatusCode, test, web, App};
    use serde_json::json;

    #[actix_web::test]
    async fn monitor_rejects_remote_and_unknown_commands() {
        let app = test::init_service(
            App::new()
                .app_data(web::Data::new(crate::ListeningPort(3000)))
                .app_data(web::Data::new(
                    crate::services::monitor_process::MonitorProcess::default(),
                ))
                .configure(super::configure),
        )
        .await;
        for (origin, action, status) in [
            ("https://example.invalid", "refresh", StatusCode::FORBIDDEN),
            ("http://127.0.0.1:3000", "shutdown", StatusCode::BAD_REQUEST),
            (
                "http://127.0.0.1:3000",
                "capture.report",
                StatusCode::BAD_REQUEST,
            ),
        ] {
            let request = test::TestRequest::post()
                .uri("/monitor/commands")
                .insert_header(("host", "127.0.0.1:3000"))
                .insert_header(("origin", origin))
                .set_json(json!({"action": action, "args": {}}))
                .to_request();
            assert_eq!(test::call_service(&app, request).await.status(), status);
        }
    }
}
