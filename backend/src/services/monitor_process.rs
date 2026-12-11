use std::{path::PathBuf, process::Stdio, time::Duration};

use anyhow::{bail, Context, Result};
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines},
    process::{Child, ChildStdin, ChildStdout, Command},
    sync::Mutex,
    time::timeout,
};

#[derive(Default)]
pub(crate) struct MonitorProcess {
    connection: Mutex<Option<Connection>>,
    stress_port: Option<u16>,
}

#[derive(Deserialize)]
pub(crate) struct Reply {
    version: u32,
    id: u64,
    pub(crate) ok: bool,
    pub(crate) data: Option<Value>,
    pub(crate) error: Option<Value>,
}

impl Reply {
    pub(crate) fn message(&self) -> &str {
        self.error
            .as_ref()
            .and_then(|error| {
                error
                    .as_str()
                    .or_else(|| error.get("message").and_then(Value::as_str))
            })
            .unwrap_or("监测操作失败")
    }
}

struct Connection {
    child: Child,
    stdin: ChildStdin,
    lines: Lines<BufReader<ChildStdout>>,
    id: u64,
    #[cfg(windows)]
    _job: std::os::windows::io::OwnedHandle,
}

const REQUEST_TIMEOUT: Duration = Duration::from_secs(8);
const STRESS_STARTUP_TIMEOUT: Duration = Duration::from_secs(20);
const STRESS_QUEUE_TIMEOUT: Duration = Duration::from_secs(30);

impl MonitorProcess {
    pub(crate) fn stress(port: u16) -> Self {
        Self {
            connection: Mutex::new(None),
            stress_port: Some(port),
        }
    }

    pub(crate) async fn request(&self, action: &str, args: Value) -> Result<Reply> {
        let (startup_timeout, queue_timeout) = if self.stress_port.is_some() {
            (STRESS_STARTUP_TIMEOUT, STRESS_QUEUE_TIMEOUT)
        } else {
            (REQUEST_TIMEOUT, REQUEST_TIMEOUT)
        };
        let mut slot = timeout(queue_timeout, self.connection.lock())
            .await
            .context("等待控制器连接超时")?;
        // Taking ownership across the await makes a cancelled request drop its
        // outstanding connection instead of leaving an unread reply in the pipe.
        let mut existing = slot.take();
        if existing
            .as_mut()
            .is_some_and(|connection| !matches!(connection.child.try_wait(), Ok(None)))
        {
            existing = None;
        }
        let mut connection = match existing {
            Some(connection) => connection,
            None => timeout(startup_timeout, Connection::open(self.stress_port))
                .await
                .context("等待控制器启动超时")??,
        };
        match timeout(REQUEST_TIMEOUT, connection.send(action, args)).await {
            Ok(Ok(reply)) => {
                *slot = Some(connection);
                Ok(reply)
            }
            result => {
                connection.close().await;
                result.context("等待控制器响应超时")?
            }
        }
    }

    pub(crate) async fn shutdown(&self) {
        if let Some(mut connection) = self.connection.lock().await.take() {
            let _ = timeout(
                Duration::from_secs(if self.stress_port.is_some() { 8 } else { 2 }),
                connection.send("shutdown", json!({})),
            )
            .await;
            connection.close().await;
        }
    }
}

impl Connection {
    async fn open(stress_port: Option<u16>) -> Result<Self> {
        let (root, executable) = if stress_port.is_some() {
            helper_executable(
                "tools/stress/adlink-stress.exe",
                "当前发布包缺少压力测试控制器。",
            )?
        } else {
            sensor_executable()?
        };
        let mut command = Command::new(executable);
        #[cfg(windows)]
        command.creation_flags(0x0800_0000);
        if let Some(port) = stress_port {
            command.env(
                "ADLINK_STRESS_MONITOR_URL",
                format!("http://127.0.0.1:{port}"),
            );
        }
        let mut child = command
            .arg(if stress_port.is_some() {
                "serve"
            } else {
                "monitor"
            })
            .current_dir(&root)
            .env("ADLINK_MONITOR_ROOT", root)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .context(if stress_port.is_some() { "无法启动压力测试控制器" } else { "无法启动监测采集器" })?;
        #[cfg(windows)]
        let job = process_job(&child).context("无法管理控制器进程树")?;
        let stdin = child.stdin.take().context("缺少采集器输入流")?;
        let mut lines = BufReader::new(child.stdout.take().context("缺少采集器输出流")?).lines();
        let ready: Value =
            serde_json::from_str(&lines.next_line().await?.context("采集器提前退出")?)?;
        if ready.get("version").and_then(Value::as_u64) != Some(1)
            || ready.get("ready").and_then(Value::as_bool) != Some(true)
        {
            bail!("采集器协议握手失败");
        }
        Ok(Self {
            child,
            stdin,
            lines,
            id: 0,
            #[cfg(windows)]
            _job: job,
        })
    }

    async fn send(&mut self, action: &str, args: Value) -> Result<Reply> {
        self.id += 1;
        let mut bytes = serde_json::to_vec(
            &json!({"version": 1, "id": self.id, "action": action, "args": args}),
        )?;
        bytes.push(b'\n');
        self.stdin.write_all(&bytes).await?;
        self.stdin.flush().await?;
        let line = self.lines.next_line().await?.context("采集器提前退出")?;
        let reply: Reply = serde_json::from_str(&line).context("采集器响应格式错误")?;
        if reply.version != 1 || reply.id != self.id {
            bail!("采集器响应编号不匹配");
        }
        Ok(reply)
    }

    async fn close(self) {
        let Connection {
            mut child, stdin, ..
        } = self;
        drop(stdin);
        if timeout(Duration::from_secs(2), child.wait()).await.is_err() {
            let _ = child.kill().await;
        }
    }
}

pub(crate) fn sensor_available() -> bool {
    sensor_executable().is_ok()
}

fn sensor_executable() -> Result<(PathBuf, PathBuf)> {
    helper_executable(
        "tools/sensors/adlink-sensors.exe",
        "当前发布包缺少系统监测采集器，请使用包含传感器组件的便携包或安装包。",
    )
}

fn helper_executable(relative: &str, missing: &str) -> Result<(PathBuf, PathBuf)> {
    let current = std::env::current_exe()?;
    let parent = current.parent().context("无法定位程序目录")?;
    // An installed application has the helper next to its scripts under tools/sensors.
    for root in parent.ancestors().take(6) {
        let path = root.join(relative);
        if path.is_file() && root.join("scripts").is_dir() {
            return Ok((root.to_owned(), path));
        }
    }
    bail!("{missing}")
}

#[cfg(windows)]
fn process_job(child: &Child) -> Result<std::os::windows::io::OwnedHandle> {
    use std::{
        mem::size_of,
        os::windows::io::{FromRawHandle, OwnedHandle},
    };
    use windows::{
        core::PCWSTR,
        Win32::{
            Foundation::HANDLE,
            System::JobObjects::{
                AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation,
                SetInformationJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
                JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
            },
        },
    };

    let process = HANDLE(child.raw_handle().context("无法读取采集器进程句柄")?);
    let raw = unsafe { CreateJobObjectW(None, PCWSTR::null()) }?;
    let job = unsafe { OwnedHandle::from_raw_handle(raw.0) };
    let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    unsafe {
        SetInformationJobObject(
            raw,
            JobObjectExtendedLimitInformation,
            (&limits as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
            size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        )?;
        AssignProcessToJobObject(raw, process)?;
    }
    Ok(job)
}
