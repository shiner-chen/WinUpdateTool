use std::time::Duration;

use actix_web::{get, post, web, HttpRequest, HttpResponse};
use serde::Deserialize;
use serde_json::Value;
use tokio::sync::broadcast;

use crate::api::script::{is_local_request, run_query, run_script_request, MaintenanceLock};
use crate::{maintenance::Query, models::response::ApiResponse};

pub type PatchEvents = broadcast::Sender<Value>;
const SEARCH_TIMEOUT: Duration = Duration::from_secs(600);

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum PatchMode {
    Online,
    Offline,
}

#[derive(Deserialize)]
struct InstallRequest {
    mode: PatchMode,
    #[serde(default = "all_patches")]
    patches: Vec<String>,
    directory: Option<String>,
    #[serde(default)]
    update_ids: Vec<String>,
    #[serde(default)]
    auto_reboot: bool,
    plan_run: Option<Value>,
}

fn all_patches() -> Vec<String> {
    vec!["all".into()]
}

impl InstallRequest {
    fn script(self) -> Result<(&'static str, Vec<String>), &'static str> {
        if self.auto_reboot {
            return Err("请在安装完成后根据提示手动重启");
        }
        let mut ids = self.patches;
        for item in &mut ids {
            item.make_ascii_uppercase();
        }
        ids.sort_unstable();
        ids.dedup();
        if ids.is_empty()
            || ids.len() > 100
            || (ids.as_slice() != ["ALL"]
                && ids.iter().any(|item| !valid_kb(item)))
        {
            return Err("请选择有效的 KB 编号或全部补丁");
        }

        if self.update_ids.len() > 100 || !self.update_ids.iter().all(|id| valid_update_id(id))
            || (!self.update_ids.is_empty() && !matches!(self.mode, PatchMode::Online))
        {
            return Err("Windows Update 更新 ID 无效");
        }

        let mut args = vec!["-Selection".into(), ids.join(",")];
        if !self.update_ids.is_empty() {
            args.extend(["-UpdateIds".into(), self.update_ids.join(",")]);
        }
        let script = match self.mode {
            PatchMode::Online => "patch/online-patch.ps1",
            PatchMode::Offline => {
                let dir = self.directory.ok_or("请输入本地离线补丁目录")?;
                let bytes = dir.as_bytes();
                if bytes.len() < 3
                    || !bytes[0].is_ascii_alphabetic()
                    || bytes[1] != b':'
                    || !matches!(bytes[2], b'\\' | b'/')
                    || dir.contains('"')
                    || dir.chars().any(char::is_control)
                {
                    return Err("请输入 Windows 本地补丁目录的绝对路径");
                }
                args.extend(["-Directory".into(), dir]);
                "patch/offline-patch.ps1"
            }
        };
        Ok((script, args))
    }
}

fn valid_update_id(id: &str) -> bool {
    id.len() == 36 && id.bytes().enumerate().all(|(index, byte)| {
        if matches!(index, 8 | 13 | 18 | 23) { byte == b'-' } else { byte.is_ascii_hexdigit() }
    })
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CatalogRequest {
    directory: String,
    update_ids: Vec<String>,
    #[serde(default)]
    install: bool,
}

#[post("/patches/download")]
async fn download(req: HttpRequest, body: web::Json<CatalogRequest>, lock: MaintenanceLock) -> HttpResponse {
    let request = body.into_inner();
    if request.update_ids.is_empty() || request.update_ids.len() > 100
        || !request.update_ids.iter().all(|id| valid_update_id(id))
        || request.directory.len() > 1024
        || !crate::services::local_data::is_windows_drive_path(&request.directory)
    {
        return HttpResponse::BadRequest().json(ApiResponse::<()>::err("请选择有效的补丁和本地保存目录"));
    }
    let mut args = vec!["-Directory".into(), request.directory, "-UpdateIds".into(), request.update_ids.join(",")];
    if request.install { args.push("-Install".into()); }
    run_script_request(req, lock, "patch/catalog-patch.ps1", args, None, None, None).await
}

fn valid_kb(item: &str) -> bool {
    item.strip_prefix("KB").is_some_and(|digits| {
        (5..=10).contains(&digits.len()) && digits.bytes().all(|byte| byte.is_ascii_digit())
    })
}

#[derive(Deserialize)]
struct BackupRequest {
    directory: String,
}

#[post("/patches/backup")]
async fn backup(req: HttpRequest, body: web::Json<BackupRequest>, lock: MaintenanceLock) -> HttpResponse {
    let directory = body.into_inner().directory;
    if !crate::services::local_data::is_windows_drive_path(&directory) {
        return HttpResponse::BadRequest().json(ApiResponse::<()>::err("请输入有效的本地补丁目录"));
    }
    run_script_request(req, lock, "patch/backup-cache.ps1", vec!["-Directory".into(), directory],
        Some(SEARCH_TIMEOUT), None, None).await
}

#[get("/patches/available")]
async fn available(req: HttpRequest) -> HttpResponse {
    if !is_local_request(&req) { return HttpResponse::Forbidden().finish(); }
    query(Query::AvailablePatches).await
}

#[get("/patches/installed")]
async fn installed(req: HttpRequest) -> HttpResponse {
    if !is_local_request(&req) { return HttpResponse::Forbidden().finish(); }
    query(Query::InstalledPatches).await
}

async fn query(query: Query) -> HttpResponse {
    let (status, response) = run_query(query).await;
    HttpResponse::build(status).json(response)
}

#[post("/patches/install")]
async fn install(
    req: HttpRequest,
    body: web::Json<InstallRequest>,
    lock: MaintenanceLock,
    events: web::Data<PatchEvents>,
) -> HttpResponse {
    let mut request = body.into_inner();
    let plan_run = request.plan_run.take().map(|value| value.to_string());
    if plan_run.as_ref().is_some_and(|input| input.len() > 65_536) {
        return HttpResponse::BadRequest().json(ApiResponse::<()>::err("执行计划运行记录过大"));
    }
    match request.script() {
        Ok((script, mut args)) => {
            if script == "patch/offline-patch.ps1" {
                args.push("-TrackQueue".into());
                if plan_run.is_some() { args.push("-PlanInput".into()); }
            }
            run_script_request(req, lock, script, args, None, Some(events.get_ref().clone()), plan_run).await
        }
        Err(message) => HttpResponse::BadRequest().json(ApiResponse::<()>::err(message)),
    }
}

#[get("/patches/offline-queue")]
async fn offline_queue(req: HttpRequest) -> HttpResponse {
    if !is_local_request(&req) { return HttpResponse::Forbidden().finish(); }
    let (status, response) = crate::api::script::run_script(
        "patch/offline-patch.ps1", vec!["-QueueStatus".into()], Some(Duration::from_secs(20)), |_| {},
    ).await;
    HttpResponse::build(status).insert_header(("Cache-Control", "no-store")).json(response)
}

#[post("/patches/offline-queue")]
async fn resume_offline_queue(req: HttpRequest, lock: MaintenanceLock, events: web::Data<PatchEvents>) -> HttpResponse {
    run_script_request(req, lock, "patch/offline-patch.ps1", vec!["-ResumeQueue".into()], None, Some(events.get_ref().clone()), None).await
}

#[get("/patches/progress")]
async fn progress(req: HttpRequest, stream: web::Payload, events: web::Data<PatchEvents>) -> actix_web::Result<HttpResponse> {
    use actix_ws::Message;
    use futures_util::StreamExt;
    if !is_local_request(&req) {
        return Ok(HttpResponse::Forbidden().finish());
    }

    let (response, mut session, mut incoming) = actix_ws::handle(&req, stream)?;
    let mut receiver = events.subscribe();
    actix_web::rt::spawn(async move {
        loop {
            tokio::select! {
                message = incoming.next() => match message {
                    Some(Ok(Message::Ping(bytes))) => {
                        if session.pong(&bytes).await.is_err() { break; }
                    }
                    Some(Ok(Message::Close(reason))) => {
                        let _ = session.close(reason).await;
                        return;
                    }
                    Some(Ok(_)) => {}
                    _ => break,
                },
                event = receiver.recv() => match event {
                    Ok(event) => {
                        if session.text(event.to_string()).await.is_err() { break; }
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => {
                        let event = serde_json::json!({ "type": "gap", "message": "部分实时日志未收到，请查看本机安装日志" });
                        if session.text(event.to_string()).await.is_err() { break; }
                    }
                    Err(broadcast::error::RecvError::Closed) => break,
                },
            }
        }
        let _ = session.close(None).await;
    });
    Ok(response)
}

#[cfg(windows)]
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BrowseDirectoryRequest {
    current_directory: String,
}

#[cfg(windows)]
#[post("/patches/browse-directory")]
async fn browse_directory(req: HttpRequest, body: web::Json<BrowseDirectoryRequest>) -> HttpResponse {
    if !req.headers().contains_key("origin") || !is_local_request(&req) {
        return HttpResponse::Forbidden()
            .json(ApiResponse::<()>::err("请从本机维护工具页面打开文件夹选择器"));
    }

    static DIALOG: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    let Ok(dialog) = DIALOG.try_lock() else {
        return HttpResponse::Conflict()
            .json(ApiResponse::<()>::err("文件夹选择器已打开，请先完成选择"));
    };
    let request = body.into_inner();
    // Keep the dialog guard in the blocking task if the browser disconnects.
    let result = web::block(move || {
        let _dialog = dialog;
        crate::patch_directory::choose_folder(None, &request.current_directory)
    })
    .await;

    match result {
        Ok(Ok(directory)) => HttpResponse::Ok().json(ApiResponse::ok(
            "文件夹选择已结束",
            serde_json::json!({ "directory": directory }),
        )),
        error => {
            tracing::warn!(?error, "打开补丁文件夹选择器失败");
            HttpResponse::InternalServerError()
                .json(ApiResponse::<()>::err("Windows 文件夹选择器打开失败"))
        }
    }
}

pub fn configure(cfg: &mut web::ServiceConfig) {
    #[cfg(windows)]
    cfg.service(browse_directory);
    cfg.service(available).service(installed).service(install).service(download).service(backup).service(progress).service(offline_queue).service(resume_offline_queue);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_local_offline_directory_and_normalizes_kb() {
        let request = serde_json::from_str::<InstallRequest>(
            r#"{"mode":"offline","directory":"C:\\Offline Updates","patches":["kb5034441","KB5034441"]}"#,
        ).unwrap();
        let (script, args) = request.script().unwrap();
        assert_eq!(script, "patch/offline-patch.ps1");
        assert_eq!(args, ["-Selection", "KB5034441", "-Directory", "C:\\Offline Updates"]);
    }

    #[test]
    fn rejects_remote_directory_invalid_ids_and_automatic_restart() {
        for body in [
            r#"{"mode":"offline","directory":"\\\\server\\share"}"#,
            r#"{"mode":"online","patches":["all","KB5034441"]}"#,
            r#"{"mode":"online","auto_reboot":true}"#,
        ] {
            let request = serde_json::from_str::<InstallRequest>(body).unwrap();
            assert!(request.script().is_err());
        }
    }
}
