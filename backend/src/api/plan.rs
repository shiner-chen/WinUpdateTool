use std::{
    collections::HashSet,
    fs::{self, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
};

use actix_web::{get, put, web, HttpRequest, HttpResponse};
use serde::{Deserialize, Serialize};

use super::script::is_local_request;
use crate::models::response::ApiResponse;

#[derive(Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Plan {
    tasks: Vec<String>,
}

impl Plan {
    fn valid(&self) -> bool {
        let mut seen = HashSet::new();
        self.tasks.len() <= 64 && self.tasks.iter().all(|task| {
            (1..=64).contains(&task.len())
                && task.bytes().all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'_')
                && seen.insert(task)
        })
    }
}

fn plan_path() -> io::Result<PathBuf> {
    let directory = std::env::var_os("LOCALAPPDATA")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "LOCALAPPDATA is unavailable"))?;
    Ok(directory.join("ADLINK Maintenance Tool").join("execution-plan.json"))
}

fn read_plan(path: &Path) -> io::Result<Option<Plan>> {
    let bytes = match fs::read(path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error),
    };
    let plan: Plan = serde_json::from_slice(&bytes)?;
    if !plan.valid() {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "Invalid execution plan"));
    }
    Ok(Some(plan))
}

fn save_plan(path: &Path, plan: &Plan) -> io::Result<()> {
    let directory = path.parent().ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "Missing plan directory"))?;
    let bytes = serde_json::to_vec_pretty(plan)?;
    fs::create_dir_all(directory)?;
    let temporary = directory.join(format!(".execution-plan-{}.tmp", uuid::Uuid::new_v4()));
    let mut file = OpenOptions::new().create_new(true).write(true).open(&temporary)?;
    let written = file.write_all(&bytes).and_then(|()| file.sync_all());
    drop(file);
    let result = written.and_then(|()| fs::rename(&temporary, path));
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result
}

#[get("/plan")]
async fn get_plan(req: HttpRequest) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    match web::block(|| read_plan(&plan_path()?)).await {
        Ok(Ok(plan)) => HttpResponse::Ok()
            .insert_header(("Cache-Control", "no-store"))
            .json(ApiResponse::ok("已读取执行计划", serde_json::json!({ "plan": plan }))),
        error => {
            tracing::warn!(?error, "读取执行计划失败");
            HttpResponse::InternalServerError().json(ApiResponse::<()>::err("无法读取本机执行计划"))
        }
    }
}

#[put("/plan")]
async fn put_plan(req: HttpRequest, body: web::Json<Plan>) -> HttpResponse {
    if !is_local_request(&req) {
        return HttpResponse::Forbidden().finish();
    }
    let plan = body.into_inner();
    if !plan.valid() {
        return HttpResponse::BadRequest().json(ApiResponse::<()>::err("执行计划的任务列表无效"));
    }
    match web::block(move || save_plan(&plan_path()?, &plan)).await {
        Ok(Ok(())) => HttpResponse::Ok().json(ApiResponse::ok("执行计划已保存", ())),
        error => {
            tracing::warn!(?error, "保存执行计划失败");
            HttpResponse::InternalServerError().json(ApiResponse::<()>::err("无法保存本机执行计划"))
        }
    }
}

pub fn configure(cfg: &mut web::ServiceConfig) {
    cfg.service(get_plan).service(put_plan);
}


#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn save_replaces_existing_plan_and_preserves_empty_selection() {
        let directory = std::env::temp_dir().join(format!("adlink-plan-test-{}", uuid::Uuid::new_v4()));
        let path = directory.join("execution-plan.json");
        assert!(read_plan(&path).unwrap().is_none());
        save_plan(&path, &Plan { tasks: vec!["driver_backup".into()] }).unwrap();
        assert_eq!(read_plan(&path).unwrap().unwrap().tasks, ["driver_backup"]);
        save_plan(&path, &Plan { tasks: vec![] }).unwrap();
        assert!(read_plan(&path).unwrap().unwrap().tasks.is_empty());
        assert_eq!(std::fs::read_dir(&directory).unwrap().count(), 1);
        std::fs::remove_file(&path).unwrap();
        std::fs::remove_dir(directory).unwrap();
    }
}
