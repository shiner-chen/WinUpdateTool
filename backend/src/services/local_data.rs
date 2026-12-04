use std::{fs, io, path::PathBuf};

use serde::{de::DeserializeOwned, Deserialize, Serialize};

pub(crate) const SETTINGS: &str = "directories.json";

pub(crate) fn data_path(name: &str) -> io::Result<PathBuf> {
    let directory = std::env::var_os("LOCALAPPDATA")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "LOCALAPPDATA is unavailable"))?;
    Ok(directory.join("ADLINK Maintenance Tool").join(name))
}

pub(crate) fn is_windows_drive_path(path: &str) -> bool {
    let bytes = path.as_bytes();
    bytes.len() >= 3
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && matches!(bytes[2], b'\\' | b'/')
        && !path.contains('"')
        && !path.chars().any(char::is_control)
}

#[derive(Deserialize, Serialize)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct Directories {
    backup: String,
    install: String,
    download: String,
    patches: String,
    logs: String,
}

impl Default for Directories {
    fn default() -> Self {
        Self {
            backup: r"C:\DriverBackup".into(),
            install: r"C:\DriverBackup".into(),
            download: String::new(),
            patches: r"C:\WindowsPatches".into(),
            logs: String::new(),
        }
    }
}

impl Directories {
    pub(crate) fn valid(&self) -> bool {
        [&self.backup, &self.install, &self.patches]
            .into_iter()
            .all(|path| path.len() <= 1024 && is_windows_drive_path(path))
            && [&self.download, &self.logs]
                .into_iter()
                .all(|path| path.is_empty() || (path.len() <= 1024 && is_windows_drive_path(path)))
    }
}

pub(crate) fn read_json<T: DeserializeOwned + Default>(name: &str) -> io::Result<T> {
    match fs::read(data_path(name)?) {
        Ok(bytes) => serde_json::from_slice(&bytes).map_err(io::Error::from),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(T::default()),
        Err(error) => Err(error),
    }
}

pub(crate) fn script_log_directory() -> Option<String> {
    let directories = read_json::<Directories>(SETTINGS).ok()?;
    (directories.valid() && !directories.logs.is_empty()).then_some(directories.logs)
}
