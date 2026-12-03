use std::time::Duration;

use actix_web::{get, post, web, HttpRequest, HttpResponse};
use serde::{Deserialize, Deserializer, Serialize};

use super::script::{is_local_request, run_script, run_script_request, MaintenanceLock};
use crate::models::response::ApiResponse;

#[derive(Deserialize)]
struct BackupRequest {
    backup_path: String,
    #[serde(default, deserialize_with = "deserialize_inf_names")]
    inf_names: Option<Vec<String>>,
}

fn deserialize_inf_names<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<Vec<String>>, D::Error> {
    Vec::deserialize(deserializer).map(Some)
}

fn is_published_inf_name(name: &str) -> bool {
    name.strip_prefix("oem")
        .and_then(|name| name.strip_suffix(".inf"))
        .is_some_and(|digits| {
            (1..=10).contains(&digits.len()) && digits.bytes().all(|byte| byte.is_ascii_digit())
        })
}

#[get("/drivers/list")]
async fn list(req: HttpRequest) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    let (status, response) = run_script(
        "driver/driver-list.ps1",
        vec![],
        Some(Duration::from_secs(120)),
        |_| {},
    )
    .await;
    HttpResponse::build(status).json(response)
}

#[post("/drivers/backup")]
async fn backup(
    req: HttpRequest,
    body: web::Json<BackupRequest>,
    lock: MaintenanceLock,
) -> HttpResponse {
    let BackupRequest { backup_path: path, inf_names } = body.into_inner();
    if !is_windows_drive_path(&path) {
        return HttpResponse::BadRequest().json(ApiResponse::<()>::err(
            "请输入 Windows 本地备份目录的绝对路径",
        ));
    }

    let mut args = vec!["-Destination".into(), path];
    let input = if let Some(mut names) = inf_names {
        for name in &mut names {
            name.make_ascii_lowercase();
        }
        if names.is_empty() || names.iter().any(|name| !is_published_inf_name(name)) {
            return HttpResponse::BadRequest()
                .json(ApiResponse::<()>::err("请勾选有效的第三方驱动"));
        }
        names.sort_unstable();
        names.dedup();
        args.push("-Selected".into());
        match serde_json::to_string(&names) {
            Ok(input) => Some(input),
            Err(_) => return HttpResponse::InternalServerError()
                .json(ApiResponse::<()>::err("无法准备驱动备份请求")),
        }
    } else {
        None
    };

    run_script_request(req, lock, "driver/driver-export.ps1", args, None, None, input).await
}

#[derive(Deserialize)]
struct InstallRequest {
    mode: OfflineMode,
    directory: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum OfflineMode {
    Offline,
}

#[post("/drivers/update")]
async fn update(
    req: HttpRequest,
    body: web::Json<InstallRequest>,
    lock: MaintenanceLock,
) -> HttpResponse {
    let InstallRequest {
        mode: OfflineMode::Offline,
        directory,
    } = body.into_inner();
    if !is_windows_drive_path(&directory) {
        return HttpResponse::BadRequest().json(ApiResponse::<()>::err(
            "请输入 Windows 本地驱动目录的绝对路径",
        ));
    }

    run_script_request(
        req,
        lock,
        "driver/driver-install.ps1",
        vec!["-Source".into(), directory],
        None,
        None,
        None,
    )
    .await
}

#[derive(Deserialize)]
struct OfflinePackagesRequest {
    directory: Option<String>,
}

#[post("/drivers/install-packages")]
async fn install_packages(
    req: HttpRequest,
    body: web::Json<OfflinePackagesRequest>,
    lock: MaintenanceLock,
) -> HttpResponse {
    let mut args = vec!["-Packages".into()];
    if let Some(directory) = body.into_inner().directory {
        if !is_windows_drive_path(&directory) {
            return HttpResponse::BadRequest()
                .json(ApiResponse::<()>::err("请输入 Windows 本地驱动包目录的绝对路径"));
        }
        args.extend(["-Source".into(), directory]);
    }
    run_script_request(req, lock, "driver/driver-install.ps1", args, None, None, None).await
}

fn is_windows_drive_path(path: &str) -> bool {
    let bytes = path.as_bytes();
    bytes.len() >= 3
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && matches!(bytes[2], b'\\' | b'/')
        && !path.contains('"')
        && !path.chars().any(char::is_control)
}

#[derive(Deserialize)]
struct CatalogRequest {
    model: Option<String>,
    windows: Option<String>,
}

#[get("/drivers/catalog")]
async fn catalog(req: HttpRequest, query: web::Query<CatalogRequest>) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    let mut args = Vec::new();
    let query = query.into_inner();
    if let Some(model) = query.model {
        if !is_catalog_model(&model) {
            return HttpResponse::BadRequest().json(ApiResponse::<()>::err("型号无效"));
        }
        args.extend(["-Model".into(), model]);
    }
    if let Some(windows) = query.windows {
        if !matches!(windows.as_str(), "Windows 10" | "Windows 11") {
            return HttpResponse::BadRequest()
                .json(ApiResponse::<()>::err("请选择 Windows 10 或 Windows 11"));
        }
        args.extend(["-Windows".into(), windows]);
    }
    let (status, response) = run_script(
        "driver/adlink-packages.ps1",
        args,
        Some(Duration::from_secs(110)),
        |_| {},
    )
    .await;
    HttpResponse::build(status).json(response)
}

fn is_catalog_model(model: &str) -> bool {
    model.len() <= 64
        && model.bytes().next().is_some_and(|byte| byte.is_ascii_alphanumeric())
        && model.bytes().all(|byte| byte.is_ascii_alphanumeric() || b" -_.".contains(&byte))
}

#[derive(Deserialize, Serialize)]
struct AdlinkCredentials {
    email: String,
    password: String,
}

#[derive(Deserialize)]
struct DownloadRequest {
    model: String,
    category: String,
    package_id: i32,
    directory: Option<String>,
    credentials: AdlinkCredentials,
    #[serde(default)]
    install: bool,
}

#[post("/drivers/download")]
async fn download(
    req: HttpRequest,
    body: web::Json<DownloadRequest>,
    lock: MaintenanceLock,
) -> HttpResponse {
    let body = body.into_inner();
    if !is_catalog_model(&body.model)
        || !matches!(body.category.as_str(), "Windows 10" | "Windows 11" | "Windows 10\\11" | "All")
        || body.package_id <= 0
    {
        return HttpResponse::BadRequest().json(ApiResponse::<()>::err("请选择官网目录中的驱动包"));
    }

    let mut args = vec![
        "-Model".into(), body.model,
        "-Category".into(), body.category,
        "-PackageId".into(), body.package_id.to_string(),
    ];
    if body.install {
        args.push("-Install".into());
    }
    if let Some(directory) = body.directory {
        if !is_windows_drive_path(&directory) {
            return HttpResponse::BadRequest()
                .json(ApiResponse::<()>::err("请输入 Windows 本地下载目录的绝对路径"));
        }
        args.extend(["-Destination".into(), directory]);
    }
    let credentials = AdlinkCredentials {
        email: body.credentials.email.trim().to_owned(),
        password: body.credentials.password,
    };
    if credentials.email.is_empty() || credentials.email.len() > 254
        || credentials.password.is_empty() || credentials.password.len() > 1024
    {
        return HttpResponse::BadRequest().json(ApiResponse::<()>::err("请输入有效的 ADLINK 登录邮箱和密码"));
    }
    let Ok(input) = serde_json::to_string(&credentials) else {
        return HttpResponse::InternalServerError()
            .json(ApiResponse::<()>::err("无法准备 ADLINK 登录请求"));
    };
    run_script_request(req, lock, "driver/package-download.ps1", args, None, None, Some(input)).await
}

pub fn configure(cfg: &mut web::ServiceConfig) {
    cfg.service(list)
        .service(backup)
        .service(update)
        .service(install_packages)
        .service(catalog)
        .service(download);
}

#[cfg(test)]
mod tests {
    use actix_web::{http::StatusCode, test, App};

    use super::*;

    #[actix_web::test]
    async fn rejects_empty_selections_and_non_oem_inf_names() {
        let lock = web::Data::new(tokio::sync::Mutex::new(()));
        let app = test::init_service(App::new().app_data(lock).service(backup)).await;
        for inf_names in [
            serde_json::Value::Null,
            serde_json::json!([]),
            serde_json::json!(["*"]),
            serde_json::json!(["oem2.inf", "..\\oem1.inf"]),
        ] {
            let request = test::TestRequest::post()
                .uri("/drivers/backup")
                .set_json(serde_json::json!({
                    "backup_path": "C:\\DriverBackup",
                    "inf_names": inf_names,
                }))
                .to_request();
            let response = test::call_service(&app, request).await;
            assert_eq!(response.status(), StatusCode::BAD_REQUEST);
        }
    }
}
