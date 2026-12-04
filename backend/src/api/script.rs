use std::time::Duration;

use actix_web::{http::StatusCode, web, HttpRequest, HttpResponse};
use futures_util::stream;
use serde_json::{json, Value};
use tokio::sync::{broadcast, mpsc, Mutex};

use crate::models::response::ApiResponse;
use crate::maintenance::{self, execute_script, Query, ScriptResult};
use crate::ListeningPort;

const LOG_CONTENT_TYPE: &str = "application/x-ndjson";
pub(super) type MaintenanceLock = web::Data<Mutex<()>>;

pub(super) fn is_local_request(req: &HttpRequest) -> bool {
    let Some(port) = req.app_data::<web::Data<ListeningPort>>() else {
        return false;
    };
    let local_hosts = [format!("127.0.0.1:{}", port.0), format!("localhost:{}", port.0)];
    let host = req.head().uri.authority().map(|host| host.as_str()).or_else(|| {
        req.headers().get("host").and_then(|host| host.to_str().ok())
    });
    let same_origin = req.headers().get("origin").is_none_or(|origin| {
        let expected = format!("http://{}", host.unwrap_or_default());
        origin.as_bytes() == expected.as_bytes()
    });
    host.is_some_and(|host| local_hosts.iter().any(|local| local == host)) && same_origin
}

pub(super) async fn run_script_request(
    req: HttpRequest,
    lock: MaintenanceLock,
    script: &'static str,
    args: Vec<String>,
    timeout: Option<Duration>,
    events: Option<broadcast::Sender<Value>>,
    input: Option<String>,
) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().json(ApiResponse::<()>::err("维护操作只接受本机界面或命令行的请求"));
    }
    let Ok(guard) = lock.into_inner().try_lock_owned() else {
        return HttpResponse::Conflict().json(ApiResponse::<()>::err("已有维护操作正在执行，请稍后重试"));
    };
    let streaming = req.headers().get("accept").is_some_and(|value| value == LOG_CONTENT_TYPE);
    if !streaming {
        // Keep the operation and its lock alive if the caller disconnects.
        let task = actix_web::rt::spawn(async move {
            let _guard = guard;
            let (status, result) = run_script_with_input(script, args, timeout, input, |line| {
                if let Some(events) = &events {
                    let _ = events.send(json!({ "type": "log", "message": line }));
                }
            }).await;
            if let Some(events) = &events {
                let _ = events.send(json!({ "type": "result", "status": status.as_u16(), "result": &result }));
            }
            (status, result)
        });
        return match task.await {
            Ok((status, result)) => HttpResponse::build(status).json(result),
            Err(error) => {
                tracing::error!(%error, "维护操作异常退出");
                HttpResponse::InternalServerError().json(ApiResponse::<()>::err("维护操作异常退出"))
            }
        };
    }

    let (sender, receiver) = mpsc::unbounded_channel();
    actix_web::rt::spawn(async move {
        let _guard = guard;
        let (status, result) = run_script_with_input(script, args, timeout, input, |line| {
            let event = json!({ "type": "log", "message": line });
            if let Some(events) = &events {
                let _ = events.send(event.clone());
            }
            let _ = sender.send(event);
        }).await;
        let event = json!({ "type": "result", "status": status.as_u16(), "result": result });
        if let Some(events) = events {
            let _ = events.send(event.clone());
        }
        let _ = sender.send(event);
    });
    let events = stream::unfold(receiver, |mut receiver| async {
        let event = receiver.recv().await?;
        let line = web::Bytes::from(format!("{event}\n"));
        Some((Ok::<_, actix_web::Error>(line), receiver))
    });
    HttpResponse::Ok()
        .content_type(LOG_CONTENT_TYPE)
        .insert_header(("Cache-Control", "no-store"))
        .streaming(events)
}

pub(super) async fn run_query(query: Query) -> (StatusCode, ApiResponse<Value>) {
    script_response(maintenance::query(query, |_| {}).await)
}

pub(super) async fn run_script(
    script: &str,
    args: Vec<String>,
    timeout: Option<Duration>,
    log: impl FnMut(String),
) -> (StatusCode, ApiResponse<Value>) {
    run_script_with_input(script, args, timeout, None, log).await
}

async fn run_script_with_input(
    script: &str,
    args: Vec<String>,
    timeout: Option<Duration>,
    input: Option<String>,
    log: impl FnMut(String),
) -> (StatusCode, ApiResponse<Value>) {
    script_response(execute_script(script, &args, timeout, input, log).await)
}

fn script_response(result: anyhow::Result<ScriptResult>) -> (StatusCode, ApiResponse<Value>) {
    match result {
        Ok(result) if result.success => (StatusCode::OK, ApiResponse::ok(result.message, result.data)),
        Ok(result) => {
            let status = if result.error_code.as_deref() == Some("PERMISSION_DENIED") {
                StatusCode::FORBIDDEN
            } else if result.error_code.as_deref() == Some("ADLINK_LOGIN_FAILED") {
                StatusCode::UNAUTHORIZED
            } else {
                StatusCode::INTERNAL_SERVER_ERROR
            };
            (status, ApiResponse::script_failure(result))
        }
        Err(error) => {
            tracing::error!(%error, "维护脚本执行失败");
            (StatusCode::INTERNAL_SERVER_ERROR, ApiResponse::err("维护脚本执行失败，请查看后端日志"))
        }
    }
}
