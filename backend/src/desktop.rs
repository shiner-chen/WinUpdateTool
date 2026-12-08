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
    let (ready_tx, ready_rx) = std::sync::mpsc::sync_channel(1);
    let server_thread = std::thread::spawn(move || {
        actix_web::rt::System::new().block_on(async move {
            let server = match crate::start_server(listener, server_lock, false) {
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
            }
        });
    });
    let server = ready_rx.recv().context("无法启动本机维护服务")??;

    let result = tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![
            patch_directory::browse_patch_directory
        ])
        .setup(move |app| {
            let picker = serde_json::json!({
                "identifier": "patch-directory",
                "local": false,
                "remote": { "urls": [format!("{url}*")] },
                "webviews": ["main"],
                "permissions": ["allow-browse-patch-directory"]
            });
            app.add_capability(picker.to_string())?;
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
            window.on_window_event(move |event| {
                if let WindowEvent::CloseRequested { api, .. } = event {
                    if lock.try_lock().is_err() {
                        api.prevent_close();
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

pub fn show_startup_error(error: &anyhow::Error) {
    tracing::error!(error = %format_args!("{error:#}"), "桌面程序启动失败");
    let title: Vec<u16> = "ADLINK 工控机维护工具\0".encode_utf16().collect();
    let message: Vec<u16> = "维护工具无法启动。请重新打开程序。如仍无法启动，请联系技术支持。\0".encode_utf16().collect();
    // Both strings are nul-terminated and remain alive throughout the call.
    unsafe { MessageBoxW(0, message.as_ptr(), title.as_ptr(), 0x10) };
}
