use std::net::TcpListener;
use std::path::PathBuf;

use anyhow::Context;
use tauri::{Manager, WebviewUrl, WebviewWindowBuilder, WindowEvent};
use tokio::sync::Mutex;

use crate::patch_directory;

pub fn run() -> anyhow::Result<()> {
    let runtime = std::env::current_exe()?
        .parent()
        .context("无法定位程序目录")?
        .join("WebView2");
    if runtime.join("msedgewebview2.exe").is_file() {
        std::env::set_var("WEBVIEW2_BROWSER_EXECUTABLE_FOLDER", &runtime);
    }

    let listener = TcpListener::bind(("127.0.0.1", 0)).context("无法启动本机维护服务")?;
    let address = listener.local_addr()?;
    let url: tauri::Url = format!("http://{address}/").parse()?;
    let allowed_origin = url.origin();
    let lock = std::sync::Arc::new(Mutex::new(()));
    let server_lock = lock.clone();
    let monitor = std::sync::Arc::new(crate::services::monitor_process::MonitorProcess::default());
    let stress = std::sync::Arc::new(crate::api::stress::StressProcess::new(address.port()));
    let (ready_tx, ready_rx) = std::sync::mpsc::sync_channel(1);
    let server_thread = std::thread::spawn(move || {
        actix_web::rt::System::new().block_on(async move {
            let server =
                match crate::start_server(listener, server_lock, monitor.clone(), stress.clone(), false) {
                    Ok(server) => server,
                    Err(error) => {
                        let _ = ready_tx.send(Err(error));
                        return;
                    }
                };
            if ready_tx.send(Ok(server.handle())).is_ok() {
                if let Err(error) = server.await {
                    tracing::error!(%error, "维护服务异常退出");
                }
                stress.shutdown().await;
                monitor.shutdown().await;
            }
        });
    });
    let server = ready_rx.recv().context("无法启动本机维护服务")??;

    let result = tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![
            patch_directory::browse_patch_directory,
            set_monitor_overlay, monitor_overlay_visible, open_monitor_report_directory
        ])
        .setup(move |app| {
            let picker = serde_json::json!({
                "identifier": "patch-directory",
                "local": false,
                "remote": { "urls": [format!("{url}*")] },
                "webviews": ["main"],
                "permissions": ["allow-browse-patch-directory", "allow-set-monitor-overlay", "allow-monitor-overlay-visible", "allow-open-monitor-report-directory"]
            });
            app.add_capability(picker.to_string())?;
            app.add_capability(serde_json::json!({
                "identifier": "monitor-overlay",
                "local": false,
                "remote": { "urls": [url.join("monitor-overlay")?.to_string()] },
                "webviews": ["monitor-overlay"],
                "permissions": ["allow-set-monitor-overlay"]
            }).to_string())?;
            let profile: PathBuf = app.path().app_local_data_dir()?.join("WebView2Profile");
            let window = WebviewWindowBuilder::new(app, "main", WebviewUrl::External(url))
                .title("ADLINK 工控机维护工具")
                .inner_size(1180.0, 800.0)
                .min_inner_size(760.0, 550.0)
                .data_directory(profile)
                .on_navigation(move |target| target.origin() == allowed_origin)
                .on_new_window(|target, _| {
                    if target.scheme() == "https"
                        && target.host_str() == Some("www.adlinktech.com.cn")
                        && target.port_or_known_default() == Some(443)
                        && target.username().is_empty()
                        && target.password().is_none()
                        && target.path() == "/Products/DownloadSoftwareDriver.aspx"
                    {
                        open_adlink_catalog(&target);
                    }
                    tauri::webview::NewWindowResponse::Deny
                })
                .build()?;
            let app_handle = app.handle().clone();
            window.on_window_event(move |event| {
                if let WindowEvent::CloseRequested { api, .. } = event {
                    if lock.try_lock().is_err() {
                        api.prevent_close();
                    } else if let Some(overlay) = app_handle.get_webview_window("monitor-overlay") {
                        let _ = overlay.destroy();
                    }
                }
            });
            Ok(())
        })
        .run(tauri::generate_context!());

    actix_web::rt::System::new().block_on(server.stop(true));
    let _ = server_thread.join();
    result.context("无法打开桌面窗口")
}

fn open_adlink_catalog(target: &tauri::Url) {
    use windows::core::{w, PCWSTR};
    use windows::Win32::UI::{Shell::ShellExecuteW, WindowsAndMessaging::SW_SHOWNORMAL};

    let url: Vec<u16> = target.as_str().encode_utf16().chain([0]).collect();
    // The URL is validated by the caller. The nul-terminated buffer outlives the call.
    let result = unsafe {
        ShellExecuteW(
            None,
            w!("open"),
            PCWSTR(url.as_ptr()),
            PCWSTR::null(),
            PCWSTR::null(),
            SW_SHOWNORMAL,
        )
    };
    if result.0 as isize <= 32 {
        tracing::warn!(code = result.0 as isize, "无法用默认浏览器打开 ADLINK 官网");
    }
}

#[link(name = "user32")]
extern "system" {
    fn MessageBoxW(window: isize, text: *const u16, title: *const u16, flags: u32) -> i32;
}

pub fn show_startup_error(message: &str) {
    let title: Vec<u16> = "ADLINK 工控机维护工具\0".encode_utf16().collect();
    let message: Vec<u16> = message.encode_utf16().chain([0]).collect();
    // Both strings are nul-terminated and remain alive throughout the call.
    unsafe { MessageBoxW(0, message.as_ptr(), title.as_ptr(), 0x10) };
}

#[tauri::command]
async fn set_monitor_overlay(
    window: tauri::WebviewWindow,
    visible: bool,
    size: String,
    corner: String,
    always_on_top: Option<bool>,
) -> Result<(), String> {
    let app = window.app_handle();
    let existing = app.get_webview_window("monitor-overlay");
    if !visible {
        if let Some(overlay) = existing {
            overlay.destroy().map_err(|error| error.to_string())?;
        }
        return Ok(());
    }
    let (width, height) = match size.as_str() {
        "small" => (265, 260),
        "medium" => (330, 330),
        "large" => (410, 420),
        _ => return Err("无效的悬浮窗大小".into()),
    };
    let (right, bottom) = match corner.as_str() {
        "top-left" | "top_left" => (false, false),
        "top-right" | "top_right" => (true, false),
        "bottom-left" | "bottom_left" => (false, true),
        "bottom-right" | "bottom_right" => (true, true),
        _ => return Err("无效的悬浮窗位置".into()),
    };
    let result = (|| -> anyhow::Result<()> {
        let main = app.get_webview_window("main").context("主窗口不可用")?;
        let screen = main
            .current_monitor()?
            .or(main.primary_monitor()?)
            .context("无法读取显示器工作区")?;
        let area = screen.work_area();
        let scale = screen.scale_factor();
        let margin = (12.0 * scale).round() as u32;
        let width = ((f64::from(width) * scale).round() as u32)
            .min(area.size.width.saturating_sub(margin * 2))
            .max(1);
        let height = ((f64::from(height) * scale).round() as u32)
            .min(area.size.height.saturating_sub(margin * 2))
            .max(1);
        let x = area.position.x
            + if right {
                area.size.width.saturating_sub(width + margin)
            } else {
                margin
            } as i32;
        let y = area.position.y
            + if bottom {
                area.size.height.saturating_sub(height + margin)
            } else {
                margin
            } as i32;
        let always_on_top = always_on_top.unwrap_or(true);
        let overlay = if let Some(overlay) = existing {
            overlay
        } else {
            let url = main.url()?.join("/monitor-overlay")?;
            let allowed = url.clone();
            let profile = app.path().app_local_data_dir()?.join("WebView2Profile");
            WebviewWindowBuilder::new(app, "monitor-overlay", WebviewUrl::External(url))
                .title("系统监测悬浮窗")
                .data_directory(profile)
                .always_on_top(always_on_top)
                .skip_taskbar(true)
                .focused(false)
                .visible(false)
                .on_navigation(move |target| target == &allowed)
                .on_new_window(|_, _| tauri::webview::NewWindowResponse::Deny)
                .build()?
        };
        overlay.set_size(tauri::PhysicalSize::new(width, height))?;
        overlay.set_position(tauri::PhysicalPosition::new(x, y))?;
        overlay.set_always_on_top(always_on_top)?;
        overlay.show()?;
        Ok(())
    })();
    result.map_err(|error| error.to_string())
}

#[tauri::command]
fn monitor_overlay_visible(app: tauri::AppHandle) -> bool {
    app.get_webview_window("monitor-overlay")
        .and_then(|window| window.is_visible().ok())
        .unwrap_or(false)
}

#[tauri::command]
fn open_monitor_report_directory(app: tauri::AppHandle) -> Result<(), String> {
    use std::os::windows::ffi::OsStrExt;
    use windows::core::{w, PCWSTR};
    use windows::Win32::UI::{Shell::ShellExecuteW, WindowsAndMessaging::SW_SHOWNORMAL};

    let directory = app
        .path()
        .document_dir()
        .map_err(|error| error.to_string())?
        .join("ADLINK Maintenance Tool")
        .join("Monitor Reports");
    if !directory.is_dir() {
        return Err("尚未生成监测报告目录".into());
    }
    let path: Vec<u16> = directory.as_os_str().encode_wide().chain([0]).collect();
    let result = unsafe {
        ShellExecuteW(
            None,
            w!("open"),
            PCWSTR(path.as_ptr()),
            PCWSTR::null(),
            PCWSTR::null(),
            SW_SHOWNORMAL,
        )
    };
    if result.0 as isize <= 32 {
        return Err("无法打开监测报告目录".into());
    }
    Ok(())
}
