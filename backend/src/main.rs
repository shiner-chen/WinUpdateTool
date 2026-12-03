#![cfg_attr(all(windows, feature = "desktop", not(debug_assertions)), windows_subsystem = "windows")]

use std::{net::TcpListener, sync::Arc};

use tokio::sync::Mutex;
use actix_cors::Cors;
use actix_web::{middleware, web, App, HttpResponse, HttpServer};
use tracing::info;
use tracing_subscriber::{fmt, prelude::*, EnvFilter};

mod api;
mod models;
mod diagnostic;
mod services;

#[cfg(windows)]
mod patch_directory;

#[cfg(all(windows, feature = "desktop"))]
mod desktop;

fn main() -> anyhow::Result<()> {
    tracing_subscriber::registry()
        .with(fmt::layer())
        .with(EnvFilter::from_default_env().add_directive("info".parse()?))
        .init();

    #[cfg(all(windows, feature = "desktop"))]
    if !std::env::args_os().any(|argument| argument == "--serve") {
        let result = desktop::run();
        if let Err(error) = &result {
            desktop::show_startup_error(error);
        }
        return result;
    }

    actix_web::rt::System::new().block_on(async {
        let listener = TcpListener::bind(("127.0.0.1", 3000))
            .map_err(|error| anyhow::anyhow!("无法监听 http://127.0.0.1:3000/：{error}"))?;
        start_server(listener, Arc::new(Mutex::new(())), true)?.await?;
        Ok(())
    })
}

fn start_server(
    listener: TcpListener,
    power_lock: Arc<Mutex<()>>,
    use_signals: bool,
) -> std::io::Result<actix_web::dev::Server> {
    let address = listener.local_addr()?;
    let port = web::Data::new(ListeningPort(address.port()));
    let patch_events = web::Data::new(tokio::sync::broadcast::channel::<serde_json::Value>(128).0);
    let scans = web::Data::new(diagnostic::scans::ScanStore::default());
    let power_lock = web::Data::from(power_lock);
    let server = HttpServer::new(move || {
        let cors = Cors::default()
            .allow_any_origin()
            .allow_any_method()
            .allow_any_header();

        App::new()
            .app_data(power_lock.clone())
            .app_data(port.clone())
            .app_data(scans.clone())
            .app_data(patch_events.clone())
            .wrap(cors)
            .wrap(middleware::Logger::default())
            .configure(configure_routes)
    });
    let server = if use_signals { server } else { server.disable_signals() };
    let server = server.listen(listener)?.run();
    info!("ADLINK 维护工具后端启动，监听 http://{address}/");
    Ok(server)
}

struct ListeningPort(u16);

async fn index() -> HttpResponse {
    HttpResponse::Ok()
        .content_type("text/html; charset=utf-8")
        .body(include_str!("../../frontend/index.html"))
}

async fn diagnostic_js() -> HttpResponse {
    HttpResponse::Ok().content_type("text/javascript; charset=utf-8")
        .body(include_bytes!("../../frontend/dist/diagnostic.js").as_slice())
}

async fn diagnostic_css() -> HttpResponse {
    HttpResponse::Ok().content_type("text/css; charset=utf-8")
        .body(include_bytes!("../../frontend/dist/diagnostic.css").as_slice())
}

fn configure_routes(cfg: &mut web::ServiceConfig) {
    cfg.route("/assets/diagnostic.js", web::get().to(diagnostic_js))
        .route("/assets/diagnostic.css", web::get().to(diagnostic_css));
    cfg.service(
        web::resource(["/", "/index.html"])
            .route(web::get().to(index))
            .route(web::head().to(index)),
    )
    .service(
        web::scope("/api/v1")
            .configure(api::drivers::configure)
            .configure(api::power::configure)
            .configure(api::patches::configure)
            .configure(api::system::configure)
            .configure(api::diagnostic::configure),
    );
}

#[cfg(test)]
mod tests {
    use actix_web::{http::header, test, App};

    use super::configure_routes;

    #[actix_web::test]
    async fn serves_the_embedded_homepage() {
        let app = test::init_service(App::new().configure(configure_routes)).await;

        for path in ["/", "/index.html"] {
            let request = test::TestRequest::get().uri(path).to_request();
            let response = test::call_service(&app, request).await;
            assert_eq!(response.status(), 200);
            assert_eq!(
                response.headers().get(header::CONTENT_TYPE).unwrap(),
                "text/html; charset=utf-8"
            );
            let body = test::read_body(response).await;
            let html = std::str::from_utf8(&body).unwrap();
            assert!(html.contains("ADLINK 工控机维护工具 - UI 原型"));
        }
    }
}
