use std::{
    ffi::{OsStr, OsString},
    io::{self, Write},
    process::ExitCode,
};

use adlink_maintenance_tool::maintenance::{self, Query};
use clap::{error::ErrorKind, Parser, Subcommand};
use serde::Serialize;
use serde_json::Value;

#[derive(Parser)]
#[command(name = "adlinkctl", version, about = "ADLINK 工控机维护工具")]
struct Cli {
    /// 输出机器可读的 JSON。
    #[arg(long, global = true)]
    json: bool,
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// 查询本机信息。
    #[command(subcommand)]
    System(SystemCommand),
    /// 查看实时资源和硬件健康。
    #[command(subcommand)]
    Monitor(MonitorCommand),
    /// 查询第三方驱动。
    #[command(subcommand)]
    Driver(DriverCommand),
    /// 查询 Windows 补丁。
    #[command(subcommand)]
    Patch(PatchCommand),
    /// 查看电源设置。
    #[command(subcommand)]
    Power(PowerCommand),
    /// 查看维护任务及 CLI 支持状态。
    #[command(subcommand)]
    Task(TaskCommand),
}

#[derive(Subcommand)]
enum SystemCommand {
    Info,
}

#[derive(Subcommand)]
enum MonitorCommand {
    Resources {
        /// 连续采样间隔，例如 2s。范围为 1 至 9 秒。
        #[arg(long, value_parser = parse_interval)]
        watch: Option<u64>,
    },
    Hardware,
}

#[derive(Subcommand)]
enum DriverCommand {
    List,
}

#[derive(Subcommand)]
enum PatchCommand {
    List {
        /// 查询已安装补丁。
        #[arg(
            long,
            required_unless_present = "available",
            conflicts_with = "available"
        )]
        installed: bool,
        /// 通过 Windows Update 查询可用补丁。
        #[arg(long)]
        available: bool,
    },
}

#[derive(Subcommand)]
enum PowerCommand {
    Status,
}

#[derive(Subcommand)]
enum TaskCommand {
    List,
}

fn parse_interval(value: &str) -> Result<u64, &'static str> {
    value
        .strip_suffix('s')
        .and_then(|seconds| seconds.parse::<u64>().ok())
        .filter(|seconds| (1..=9).contains(seconds))
        .ok_or("请指定 1s 到 9s 的采样间隔")
}

#[derive(Serialize)]
struct ResultEnvelope {
    schema_version: u8,
    success: bool,
    error_code: Option<String>,
    message: String,
    data: Value,
}

struct Outcome {
    exit_code: u8,
    result: ResultEnvelope,
}

impl Outcome {
    fn success(message: impl Into<String>, data: impl Serialize) -> Self {
        match serde_json::to_value(data) {
            Ok(data) => Self::new(0, None, message, data),
            Err(error) => Self::failure(5, "SERIALIZATION_FAILED", error.to_string()),
        }
    }

    fn failure(exit_code: u8, code: &str, message: impl Into<String>) -> Self {
        Self::new(exit_code, Some(code.into()), message, Value::Null)
    }

    fn new(
        exit_code: u8,
        error_code: Option<String>,
        message: impl Into<String>,
        data: Value,
    ) -> Self {
        Self {
            exit_code,
            result: ResultEnvelope {
                schema_version: 1,
                success: exit_code == 0,
                error_code,
                message: message.into(),
                data,
            },
        }
    }

    fn print(&self, json: bool) -> io::Result<()> {
        if json {
            let mut output = io::stdout().lock();
            serde_json::to_writer(&mut output, &self.result)?;
            writeln!(output)
        } else if self.result.success {
            let mut output = io::stdout().lock();
            writeln!(output, "{}", self.result.message)?;
            if !self.result.data.is_null() {
                serde_json::to_writer_pretty(&mut output, &self.result.data)?;
                writeln!(output)?;
            }
            Ok(())
        } else {
            writeln!(io::stderr().lock(), "{}", self.result.message)
        }
    }

    fn finish(self, json: bool) -> ExitCode {
        match self.print(json) {
            Ok(()) => self.exit_code.into(),
            Err(error) if error.kind() == io::ErrorKind::BrokenPipe => self.exit_code.into(),
            Err(error) => {
                let _ = writeln!(io::stderr().lock(), "{error}");
                5.into()
            }
        }
    }
}

fn main() -> ExitCode {
    let args: Vec<OsString> = std::env::args_os().collect();
    let cli = match Cli::try_parse_from(&args) {
        Ok(cli) => cli,
        Err(error)
            if matches!(
                error.kind(),
                ErrorKind::DisplayHelp | ErrorKind::DisplayVersion
            ) =>
        {
            let _ = error.print();
            return ExitCode::SUCCESS;
        }
        Err(error) => {
            let json = args
                .iter()
                .skip(1)
                .take_while(|arg| *arg != OsStr::new("--"))
                .any(|arg| arg == OsStr::new("--json"));
            return Outcome::failure(2, "INVALID_ARGUMENT", error.to_string()).finish(json);
        }
    };
    #[cfg(windows)]
    if adlink_maintenance_tool::hardware_platform::check().is_err() {
        return Outcome::failure(
            4,
            "UNSUPPORTED_HARDWARE",
            adlink_maintenance_tool::hardware_platform::UNSUPPORTED_HARDWARE,
        ).finish(cli.json);
    }
    match cli.command {
        Command::Task(TaskCommand::List) => {
            Outcome::success("维护任务清单", maintenance::task_catalog()).finish(cli.json)
        }
        Command::Monitor(MonitorCommand::Resources { watch }) => resources(watch, cli.json),
        command => {
            let query = match command {
                Command::System(SystemCommand::Info) => Query::SystemInfo,
                Command::Monitor(MonitorCommand::Hardware) => Query::HardwareMonitor,
                Command::Driver(DriverCommand::List) => Query::DriverList,
                Command::Patch(PatchCommand::List {
                    available: true, ..
                }) => Query::AvailablePatches,
                Command::Patch(PatchCommand::List { .. }) => Query::InstalledPatches,
                Command::Power(PowerCommand::Status) => Query::PowerStatus,
                Command::Monitor(MonitorCommand::Resources { .. }) | Command::Task(_) => {
                    unreachable!()
                }
            };
            run_query(query).finish(cli.json)
        }
    }
}

#[cfg(windows)]
fn run_query(query: Query) -> Outcome {
    let runtime = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(runtime) => runtime,
        Err(error) => return Outcome::failure(5, "RUNTIME_FAILED", error.to_string()),
    };
    match runtime.block_on(maintenance::query(query, |line| {
        let _ = writeln!(io::stderr().lock(), "{line}");
    })) {
        Ok(result) if result.success => Outcome::new(0, None, result.message, result.data),
        Ok(result) => {
            let code = result.error_code.unwrap_or_else(|| "SCRIPT_FAILED".into());
            let exit_code = if code == "PERMISSION_DENIED" { 3 } else { 5 };
            Outcome::new(exit_code, Some(code), result.message, result.data)
        }
        Err(error)
            if error
                .downcast_ref::<io::Error>()
                .is_some_and(|cause| cause.kind() == io::ErrorKind::NotFound) =>
        {
            Outcome::failure(4, "SCRIPT_UNAVAILABLE", format!("{error:#}"))
        }
        Err(error) => Outcome::failure(5, "SCRIPT_FAILED", format!("{error:#}")),
    }
}

#[cfg(windows)]
fn resources(watch: Option<u64>, json: bool) -> ExitCode {
    let runtime = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
        Ok(runtime) => runtime,
        Err(error) => return Outcome::failure(5, "RUNTIME_FAILED", error.to_string()).finish(json),
    };
    runtime.block_on(async {
        let monitor = maintenance::ResourceMonitor::default();
        let _ = monitor.sample().await;
        let interval = std::time::Duration::from_secs(watch.unwrap_or(1));
        let outcome = loop {
            tokio::select! {
                _ = tokio::signal::ctrl_c() => break None,
                _ = tokio::time::sleep(interval) => {}
            }
            let outcome = match monitor.sample().await {
                Ok(data) => Outcome::success("实时资源", data),
                Err(error) => Outcome::failure(5, "MONITOR_FAILED", error.to_string()),
            };
            if watch.is_none() || outcome.exit_code != 0 {
                break Some(outcome);
            }
            match outcome.print(json) {
                Ok(()) => (),
                Err(error) if error.kind() == io::ErrorKind::BrokenPipe => break None,
                Err(error) => break Some(Outcome::failure(5, "OUTPUT_FAILED", error.to_string())),
            }
        };
        monitor.shutdown().await;
        outcome.map_or(ExitCode::SUCCESS, |outcome| outcome.finish(json))
    })
}

#[cfg(not(windows))]
fn unsupported() -> Outcome {
    Outcome::failure(4, "UNSUPPORTED_PLATFORM", "当前平台尚未接入此维护操作")
}

#[cfg(not(windows))]
fn run_query(_: Query) -> Outcome {
    unsupported()
}

#[cfg(not(windows))]
fn resources(_: Option<u64>, json: bool) -> ExitCode {
    unsupported().finish(json)
}
