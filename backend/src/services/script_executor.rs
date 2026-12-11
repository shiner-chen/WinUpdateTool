use anyhow::{anyhow, Context, Result};
use std::{io, path::{Path, PathBuf}};
#[cfg(test)]
use std::process::Command;
#[cfg(all(windows, test))]
use std::os::windows::process::CommandExt;
use std::time::Duration;

use crate::models::response::ScriptResult;

#[cfg(windows)]
pub(crate) const CREATE_NO_WINDOW: u32 = 0x0800_0000;

#[cfg(windows)]
pub(crate) fn windows_system_directory() -> Result<PathBuf> {
    use std::{ffi::OsString, os::windows::ffi::OsStringExt};
    use windows::Win32::System::SystemInformation::GetSystemDirectoryW;

    let mut directory = [0; 260];
    let count = unsafe { GetSystemDirectoryW(Some(&mut directory)) } as usize;
    if count == 0 || count >= directory.len() {
        return Err(io::Error::new(io::ErrorKind::NotFound, "无法定位 Windows 系统目录").into());
    }
    Ok(PathBuf::from(OsString::from_wide(&directory[..count])))
}

#[cfg(windows)]
fn powershell() -> Result<PathBuf> {
    let executable = windows_system_directory()?.join(r"WindowsPowerShell\v1.0\powershell.exe");
    if !executable.is_file() {
        return Err(io::Error::new(io::ErrorKind::NotFound, "Windows PowerShell 5.1 不可用").into());
    }
    Ok(executable)
}

#[cfg(not(windows))]
fn powershell() -> Result<PathBuf> {
    Ok(PathBuf::from("powershell"))
}

/// PowerShell 脚本执行器
///
/// 调用 scripts/ 目录下的 PowerShell 脚本，解析其标准 JSON 输出。
/// 脚本根目录可通过环境变量 `SCRIPTS_DIR` 覆盖（测试用）。
pub struct ScriptExecutor {
    scripts_root: PathBuf,
}

impl ScriptExecutor {
    /// 默认脚本根目录：<项目根>/scripts
    pub fn new() -> Self {
        match std::env::var_os("SCRIPTS_DIR") {
            Some(directory) => Self { scripts_root: directory.into() },
            None => Self::for_installation(),
        }
    }

    pub(crate) fn for_installation() -> Self {
        let exe_dir = std::env::current_exe()
            .ok()
            .and_then(|path| path.parent().map(Path::to_path_buf));
        let scripts_root = exe_dir.as_deref()
            .into_iter()
            .flat_map(Path::ancestors)
            .take(5)
            .map(|dir| dir.join("scripts"))
            .find(|dir| dir.is_dir())
            .or_else(|| {
                // Cargo can put debug executables outside the project with --target-dir.
                #[cfg(debug_assertions)]
                {
                    let scripts = Path::new(env!("CARGO_MANIFEST_DIR")).join("../scripts");
                    if scripts.is_dir() {
                        return Some(scripts);
                    }
                }
                None
            })
            .unwrap_or_else(|| exe_dir.unwrap_or_default().join("scripts"));
        Self { scripts_root }
    }

    fn script_path(&self, script: &str) -> Result<PathBuf> {
        let path = self.scripts_root.join(script);
        if !path.is_file() {
            return Err(io::Error::new(io::ErrorKind::NotFound, format!("脚本不存在: {}", path.display())).into());
        }
        Ok(path)
    }

    #[cfg(all(windows, feature = "cli"))]
    pub(crate) fn check_available(&self, script: &str) -> Result<()> {
        self.script_path(script)?;
        powershell()?;
        Ok(())
    }

    /// 使用指定的脚本根目录（测试用）
    #[cfg(test)]
    fn with_root(root: impl Into<PathBuf>) -> Self {
        Self {
            scripts_root: root.into(),
        }
    }

    /// 执行脚本并返回解析后的结果
    ///
    /// `script_path` 相对 scripts_root，如 `power/usb-selective-suspend.ps1`
    #[cfg(test)]
    pub fn execute(&self, script_path: &str, args: &[&str]) -> Result<ScriptResult> {
        let full_path = self.script_path(script_path)?;

        let mut cmd = Command::new(powershell()?);
        #[cfg(windows)]
        cmd.creation_flags(CREATE_NO_WINDOW);
        if let Some(directory) = super::local_data::script_log_directory() {
            cmd.env("ADLINK_MAINTENANCE_LOG_DIR", directory);
        }
        cmd.args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File"])
            .arg(&full_path)
            .args(args)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped());

        let output = cmd
            .output()
            .with_context(|| format!("启动 PowerShell 失败: {}", full_path.display()))?;

        // 脚本把 JSON 写到 stdout（Write-Output），错误信息可能混在 stderr
        let stdout = String::from_utf8_lossy(&output.stdout);
        let stderr = String::from_utf8_lossy(&output.stderr);

        // stdout 可能混有日志行，取最后一个以 { 开头的 JSON 对象
        let json_line = stdout
            .lines()
            .rev()
            .find(|l| l.trim_start().starts_with('{'))
            .map(|l| l.trim())
            .ok_or_else(|| {
                anyhow!(
                    "脚本输出中未找到 JSON 结果\nstdout: {}\nstderr: {}",
                    stdout.trim(),
                    stderr.trim()
                )
            })?;

        let result: ScriptResult = serde_json::from_str(json_line)
            .with_context(|| format!("解析脚本 JSON 输出失败: {}", json_line))?;

        // 脚本失败时 exit code 为 1，但 JSON 里已有 success=false，直接以 JSON 为准
        Ok(result)
    }


    pub async fn execute_with_logs(
        &self,
        script_path: &str,
        args: &[&str],
        timeout: Option<Duration>,
        input: Option<String>,
        mut log: impl FnMut(String),
    ) -> Result<ScriptResult> {
        use std::process::Stdio;
        use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

        let full_path = self.script_path(script_path)?;
        let mut command = tokio::process::Command::new(powershell()?);
        #[cfg(windows)]
        command.creation_flags(CREATE_NO_WINDOW);
        if let Some(directory) = super::local_data::script_log_directory() {
            command.env("ADLINK_MAINTENANCE_LOG_DIR", directory);
        }
        let mut child = command
            .args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File"])
            .arg(full_path)
            .args(args)
            .stdin(if input.is_some() { Stdio::piped() } else { Stdio::null() })
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .context("启动 PowerShell 失败")?;
        let mut stdout = BufReader::new(child.stdout.take().context("缺少 PowerShell stdout")?);
        let mut stderr = child.stderr.take().context("缺少 PowerShell stderr")?;
        let mut stdin = child.stdin.take();
        let execution = async {
            let write_input = async move {
                if let (Some(input), Some(mut stdin)) = (input, stdin.take()) {
                    stdin.write_all(input.as_bytes()).await?;
                    stdin.shutdown().await?;
                }
                Ok::<_, std::io::Error>(())
            };
            let read_output = async {
                let mut result = None;
                let mut bytes = Vec::new();
                while stdout.read_until(b'\n', &mut bytes).await? != 0 {
                    let text = String::from_utf8_lossy(&bytes);
                    let line = text.trim().trim_start_matches('\u{feff}');
                    match serde_json::from_str::<ScriptResult>(line) {
                        Ok(parsed) => result = Some(parsed),
                        Err(_) if !line.is_empty() => log(line.to_owned()),
                        Err(_) => {}
                    }
                    bytes.clear();
                }
                Ok::<_, std::io::Error>(result)
            };
            let read_errors = async {
                let mut bytes = Vec::new();
                stderr.read_to_end(&mut bytes).await?;
                Ok::<_, std::io::Error>(bytes)
            };
            let (result, errors, status, ()) =
                tokio::try_join!(read_output, read_errors, child.wait(), write_input)?;
            let result = result.with_context(|| {
                format!("缺少脚本 JSON 结果: {status}, {}", String::from_utf8_lossy(&errors))
            })?;
            if result.success && !status.success() {
                return Err(anyhow!("PowerShell 异常退出: {status}"));
            }
            Ok(result)
        };
        match timeout {
            Some(timeout) => tokio::time::timeout(timeout, execution)
                .await
                .context("PowerShell 执行超时")?,
            None => execution.await,
        }
    }

    /// 执行脚本并要求 success=true，否则报错
    #[cfg(test)]
    fn execute_ok(&self, script_path: &str, args: &[&str]) -> Result<ScriptResult> {
        let r = self.execute(script_path, args)?;
        if !r.success {
            return Err(anyhow!(
                "脚本执行失败 [{}]: {}",
                script_path,
                r.message
            ));
        }
        Ok(r)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn execute_returns_error_when_script_missing() {
        let ex = ScriptExecutor::with_root("C:/nonexistent-scripts");
        let err = ex.execute("power/whatever.ps1", &[]).unwrap_err();
        assert!(err.to_string().contains("脚本不存在"));
    }

    #[test]
    fn execute_parses_json_output() {
        // 构造临时脚本目录 + 一个输出 JSON 的 ps1
        let tmp = std::env::temp_dir().join(format!("executor-test-{}", std::process::id()));
        let power_dir = tmp.join("power");
        fs::create_dir_all(&power_dir).unwrap();

        let script = power_dir.join("echo.ps1");
        fs::write(
            &script,
            "Write-Output '{\"success\":true,\"message\":\"ok\",\"data\":{},\"timestamp\":\"2026-12-02T00:00:00\"}'",
        )
        .unwrap();

        let ex = ScriptExecutor::with_root(&tmp);
        let result = ex.execute("power/echo.ps1", &[]).unwrap();
        assert!(result.success);
        assert_eq!(result.message, "ok");

        fs::remove_dir_all(&tmp).ok();
    }

    #[test]
    fn execute_extracts_json_from_mixed_output() {
        let tmp = std::env::temp_dir().join(format!("executor-mixed-{}", std::process::id()));
        let power_dir = tmp.join("power");
        fs::create_dir_all(&power_dir).unwrap();

        // 模拟日志行 + JSON 行混合输出
        let script = power_dir.join("mixed.ps1");
        fs::write(
            &script,
            "Write-Host '[2026-12-02] [INFO] start'\nWrite-Output '{\"success\":true,\"message\":\"done\",\"data\":{},\"timestamp\":\"2026-12-02T00:00:00\"}'",
        )
        .unwrap();

        let ex = ScriptExecutor::with_root(&tmp);
        let result = ex.execute("power/mixed.ps1", &[]).unwrap();
        assert!(result.success);

        fs::remove_dir_all(&tmp).ok();
    }

    #[test]
    fn execute_ok_fails_on_success_false() {
        let tmp = std::env::temp_dir().join(format!("executor-fail-{}", std::process::id()));
        let power_dir = tmp.join("power");
        fs::create_dir_all(&power_dir).unwrap();

        let script = power_dir.join("fail.ps1");
        fs::write(
            &script,
            "Write-Output '{\"success\":false,\"message\":\"no admin\",\"error_code\":\"SCRIPT_ERROR\"}'",
        )
        .unwrap();

        let ex = ScriptExecutor::with_root(&tmp);
        let err = ex.execute_ok("power/fail.ps1", &[]).unwrap_err();
        assert!(err.to_string().contains("no admin"));

        fs::remove_dir_all(&tmp).ok();
    }
}
