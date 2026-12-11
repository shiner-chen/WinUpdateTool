fn main() {
    #[cfg(feature = "web")]
    for asset in ["app.js", "app.css"] {
        let path = format!("../frontend/dist/{asset}");
        println!("cargo:rerun-if-changed={path}");
        assert!(
            std::path::Path::new(&path).is_file(),
            "Missing {path}. Run npm ci and npm run build from frontend before building Rust."
        );
    }
    #[cfg(all(windows, feature = "desktop"))]
    {
        let manifest = tauri_build::AppManifest::new().commands(&[
            "browse_patch_directory",
            "set_monitor_overlay",
            "monitor_overlay_visible",
            "open_monitor_report_directory",
        ]);
        tauri_build::try_build(tauri_build::Attributes::new().app_manifest(manifest))
            .expect("failed to configure the desktop application");
    }
}
