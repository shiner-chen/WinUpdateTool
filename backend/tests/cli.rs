#![cfg(feature = "cli")]

use std::process::{Command, Output};

use serde_json::Value;

fn cli(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_adlinkctl"))
        .args(args)
        .output()
        .unwrap()
}

fn json_result(output: &Output) -> Value {
    serde_json::from_slice(&output.stdout)
        .unwrap_or_else(|error| panic!("{error}: {}", String::from_utf8_lossy(&output.stdout)))
}

#[test]
fn help_and_version_work_without_a_backend() {
    for args in [&["--help"][..], &["monitor", "--help"][..]] {
        let output = cli(args);
        assert!(output.status.success());
        assert!(String::from_utf8_lossy(&output.stdout).contains("Usage: adlinkctl"));
    }
    let output = cli(&["--version"]);
    assert!(output.status.success());
    assert_eq!(
        String::from_utf8_lossy(&output.stdout).trim(),
        concat!("adlinkctl ", env!("CARGO_PKG_VERSION"))
    );
}

#[test]
fn task_list_has_a_versioned_json_result_and_stable_ids() {
    let output = cli(&["task", "list", "--json"]);
    assert!(output.status.success());
    assert!(output.stderr.is_empty());
    let result = json_result(&output);
    assert_eq!(result["schema_version"], 1);
    assert_eq!(result["success"], true);
    assert!(result["error_code"].is_null());
    let tasks = result["data"].as_array().unwrap();
    for id in ["driver_inventory", "power_status", "set_high_performance"] {
        assert!(tasks.iter().any(|task| task["id"] == id));
    }
}

#[test]
fn invalid_arguments_return_two_and_keep_json_parseable() {
    for args in [
        &["power", "unknown", "--json"][..],
        &["monitor", "resources", "--watch", "0s", "--json"][..],
    ] {
        let output = cli(args);
        assert_eq!(output.status.code(), Some(2));
        let result = json_result(&output);
        assert_eq!(result["success"], false);
        assert_eq!(result["error_code"], "INVALID_ARGUMENT");
        assert!(result["data"].is_null());
    }
}

#[cfg(not(windows))]
#[test]
fn a_windows_only_query_returns_unsupported() {
    let output = cli(&["driver", "list", "--json"]);
    assert_eq!(output.status.code(), Some(4));
    assert_eq!(json_result(&output)["error_code"], "UNSUPPORTED_PLATFORM");
}

#[cfg(windows)]
#[test]
fn driver_list_preserves_script_result_and_keeps_logs_off_stdout() {
    use std::{fs, path::PathBuf};

    let path: PathBuf = std::env::temp_dir().join(format!("adlink-cli-{}", std::process::id()));
    fs::create_dir_all(path.join("driver")).unwrap();
    fs::write(
        path.join("driver/driver-list.ps1"),
        "Write-Host 'test progress'\nWrite-Output '{\"success\":true,\"message\":\"ok\",\"data\":{\"drivers\":[]}}'",
    )
    .unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_adlinkctl"))
        .env("SCRIPTS_DIR", &path)
        .args(["driver", "list", "--json"])
        .output()
        .unwrap();
    fs::remove_dir_all(&path).unwrap();

    assert!(output.status.success());
    assert_eq!(
        json_result(&output)["data"]["drivers"],
        serde_json::json!([])
    );
    assert!(String::from_utf8_lossy(&output.stderr).contains("test progress"));
}

#[cfg(windows)]
#[test]
fn missing_scripts_are_reported_as_unavailable() {
    let missing = std::env::temp_dir().join(format!("adlink-cli-missing-{}", std::process::id()));
    assert!(!missing.exists());
    let command = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_adlinkctl"))
            .env("SCRIPTS_DIR", &missing)
            .args(args)
            .output()
            .unwrap()
    };

    let catalog = json_result(&command(&["task", "list", "--json"]));
    let driver = catalog["data"]
        .as_array()
        .unwrap()
        .iter()
        .find(|task| task["id"] == "driver_inventory")
        .unwrap();
    assert_eq!(driver["available"], false);
    assert!(driver["reason"]
        .as_str()
        .is_some_and(|reason| reason.contains("driver-list.ps1")));

    let output = command(&["driver", "list", "--json"]);
    assert_eq!(output.status.code(), Some(4));
    assert_eq!(json_result(&output)["error_code"], "SCRIPT_UNAVAILABLE");
}
