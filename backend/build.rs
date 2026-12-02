fn main() {
    #[cfg(all(windows, feature = "desktop"))]
    {
        let manifest = tauri_build::AppManifest::new().commands(&["browse_patch_directory"]);
        tauri_build::try_build(tauri_build::Attributes::new().app_manifest(manifest))
            .expect("failed to configure the desktop application");
    }
}
