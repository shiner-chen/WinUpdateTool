use std::{net::TcpListener, sync::Arc};

use tokio::sync::Mutex;
use actix_cors::Cors;
use actix_web::{middleware, web, App, HttpResponse, HttpServer};
use tracing::info;
use crate::{api, diagnostic, hardware_platform, services::monitor_process::MonitorProcess};
#[cfg(all(windows, feature = "desktop"))]
use crate::desktop;
use tracing_subscriber::{fmt, prelude::*, EnvFilter};

pub fn run() -> anyhow::Result<()> {
    tracing_subscriber::registry()
        .with(fmt::layer())
        .with(EnvFilter::from_default_env().add_directive("info".parse()?))
        .init();

    #[cfg(all(windows, feature = "desktop"))]
    let show_window = !std::env::args_os().any(|argument| argument == "--serve");

    if let Err(error) = hardware_platform::check() {
        let message = hardware_platform::UNSUPPORTED_HARDWARE;
        tracing::error!(%error, "硬件平台检测未通过");
        #[cfg(all(windows, feature = "desktop"))]
        if show_window {
            desktop::show_startup_error(message);
        }
        anyhow::bail!(message);
    }

    #[cfg(all(windows, feature = "desktop"))]
    if show_window {
        let result = desktop::run();
        if let Err(error) = &result {
            tracing::error!(error = %format_args!("{error:#}"), "桌面程序启动失败");
            desktop::show_startup_error("维护工具无法启动。请重新打开程序。如仍无法启动，请联系技术支持。");
        }
        return result;
    }

    actix_web::rt::System::new().block_on(async {
        let listener = TcpListener::bind(("127.0.0.1", 3000))
            .map_err(|error| anyhow::anyhow!("无法监听 http://127.0.0.1:3000/：{error}"))?;
        let monitor = Arc::new(MonitorProcess::default());
        let stress = Arc::new(api::stress::StressProcess::new(listener.local_addr()?.port()));
        let result = start_server(listener, Arc::new(Mutex::new(())), monitor.clone(), stress.clone(), true)?.await;
        stress.shutdown().await;
        monitor.shutdown().await;
        result?;
        Ok(())
    })
}

pub(crate) fn start_server(
    listener: TcpListener,
    power_lock: Arc<Mutex<()>>,
    monitor: Arc<MonitorProcess>,
    stress: Arc<api::stress::StressProcess>,
    use_signals: bool,
) -> std::io::Result<actix_web::dev::Server> {
    let address = listener.local_addr()?;
    let port = web::Data::new(ListeningPort(address.port()));
    let patch_events = web::Data::new(tokio::sync::broadcast::channel::<serde_json::Value>(128).0);
    let scans = web::Data::new(diagnostic::scans::ScanStore::default());
    let power_lock = web::Data::from(power_lock);
    let monitor = web::Data::from(monitor);
    let stress = web::Data::from(stress);
    let server = HttpServer::new(move || {
        let cors = Cors::default()
            .allow_any_origin()
            .allow_any_method()
            .allow_any_header();

        App::new()
            .app_data(power_lock.clone())
            .app_data(monitor.clone())
            .app_data(stress.clone())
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

pub(crate) struct ListeningPort(pub(crate) u16);

async fn index() -> HttpResponse {
    HttpResponse::Ok()
        .content_type("text/html; charset=utf-8")
        .body(include_str!("../../frontend/index.html"))
}

async fn monitor_overlay() -> HttpResponse {
    HttpResponse::Ok().content_type("text/html; charset=utf-8").body(
        include_str!("../../frontend/index.html").replacen(
            "<body>",
            "<body class=\"monitor-overlay-document\"><div id=\"monitor-overlay-root\"></div>",
            1,
        ),
    )
}

async fn app_js() -> HttpResponse {
    HttpResponse::Ok().content_type("text/javascript; charset=utf-8")
        .body(include_bytes!("../../frontend/dist/app.js").as_slice())
}

async fn app_css() -> HttpResponse {
    HttpResponse::Ok().content_type("text/css; charset=utf-8")
        .body(include_bytes!("../../frontend/dist/app.css").as_slice())
}

async fn adlink_logo() -> HttpResponse {
    HttpResponse::Ok()
        .content_type("image/png")
        .body(include_bytes!("../../frontend/assets/adlink-logo.png").as_slice())
}

fn configure_routes(cfg: &mut web::ServiceConfig) {
    cfg.route("/monitor-overlay", web::get().to(monitor_overlay))
        .route("/assets/app.js", web::get().to(app_js))
        .route("/assets/app.css", web::get().to(app_css))
        .route("/assets/adlink-logo.png", web::get().to(adlink_logo));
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
            .configure(api::monitor::configure)
            .configure(api::stress::configure)
            .configure(api::diagnostic::configure)
            .configure(api::health::configure)
            .configure(api::plan::configure)
            .configure(api::settings::configure),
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
            assert!(html.contains(r#"src="/assets/adlink-logo.png""#));
            assert!(!html.contains("本机电源管理"));
        }

        let request = test::TestRequest::get().uri("/assets/adlink-logo.png").to_request();
        let response = test::call_service(&app, request).await;
        assert_eq!(response.status(), 200);
        assert_eq!(response.headers().get(header::CONTENT_TYPE).unwrap(), "image/png");
        assert_eq!(
            test::read_body(response).await.as_ref(),
            include_bytes!("../../frontend/assets/adlink-logo.png"),
        );
    }
}
