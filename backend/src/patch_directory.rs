use std::{os::windows::ffi::OsStrExt, path::Path};

use windows::{
    core::{w, HRESULT, PCWSTR},
    Win32::{
        Foundation::{ERROR_CANCELLED, HWND},
        System::Com::{
            CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize, CLSCTX_INPROC_SERVER,
            COINIT_APARTMENTTHREADED,
        },
        UI::Shell::{
            FileOpenDialog, IFileOpenDialog, IShellItem, SHCreateItemFromParsingName,
            FOS_FORCEFILESYSTEM, FOS_PATHMUSTEXIST, FOS_PICKFOLDERS, SIGDN_FILESYSPATH,
        },
    },
};

#[cfg(feature = "desktop")]
#[tauri::command]
pub async fn browse_patch_directory(
    window: tauri::WebviewWindow,
    current_directory: String,
) -> Result<Option<String>, String> {
    let (sender, receiver) = tokio::sync::oneshot::channel();
    let owner = window.clone();
    window
        .run_on_main_thread(move || {
            let result = owner
                .hwnd()
                .map_err(|error| error.to_string())
                .and_then(|hwnd| {
                    choose_folder(Some(hwnd), &current_directory).map_err(|error| error.to_string())
                });
            let _ = sender.send(result);
        })
        .map_err(|error| error.to_string())?;
    receiver.await.map_err(|error| error.to_string())?
}

pub(crate) fn choose_folder(
    hwnd: Option<HWND>,
    current_directory: &str,
) -> windows::core::Result<Option<String>> {
    // Keep the dialog on one thread. Balance each successful COM initialization.
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok()?;
        let result = show_dialog(hwnd, current_directory);
        CoUninitialize();
        result
    }
}

unsafe fn show_dialog(
    hwnd: Option<HWND>,
    current_directory: &str,
) -> windows::core::Result<Option<String>> {
    let dialog: IFileOpenDialog = CoCreateInstance(&FileOpenDialog, None, CLSCTX_INPROC_SERVER)?;
    dialog.SetOptions(
        dialog.GetOptions()? | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST,
    )?;
    dialog.SetTitle(w!("选择离线补丁目录"))?;

    let path = Path::new(current_directory);
    if matches!(path.components().next(), Some(std::path::Component::Prefix(prefix))
        if matches!(prefix.kind(), std::path::Prefix::Disk(_)))
        && path.is_absolute()
        && !current_directory.chars().any(char::is_control)
    {
        let path = path
            .as_os_str()
            .encode_wide()
            .chain([0])
            .collect::<Vec<_>>();
        if let Ok(folder) =
            SHCreateItemFromParsingName::<_, _, IShellItem>(PCWSTR(path.as_ptr()), None)
        {
            let _ = dialog.SetFolder(&folder);
        }
    }

    if let Err(error) = dialog.Show(hwnd) {
        if error.code() == HRESULT::from_win32(ERROR_CANCELLED.0) {
            return Ok(None);
        }
        return Err(error);
    }

    let path = dialog.GetResult()?.GetDisplayName(SIGDN_FILESYSPATH)?;
    let result = path.to_string();
    CoTaskMemFree(Some(path.0.cast()));
    result.map(Some).map_err(Into::into)
}
