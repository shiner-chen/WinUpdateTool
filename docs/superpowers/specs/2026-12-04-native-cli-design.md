# ADLINK 命令行维护工具设计（评审稿）

## 交付目标

提供 `adlinkctl.exe`，可在 Windows 的 CMD 和 PowerShell 中直接运行。首发支持 Windows 10/11 的 ARM64 与 x64，功能范围以当前桌面端已接通的维护操作为准。保留 Tauri 桌面版。CLI 构建和运行独立于 Tauri、WebView2、前端构建和本机 HTTP 服务。Windows 版复用系统自带 Windows PowerShell 5.1 与原生接口，随包提供应用自有脚本，无需另装 Python、Node.js 或 VC++ 运行库。

## 架构选择

| 方案 | 开发成本与部署影响 |
|---|---|
| Rust CLI 调用本机 HTTP API | 前期改动小，可沿用 JSON 和日志流。命令依赖后台服务的启动、端口和版本。默认计划顺序目前在前端，还需迁移。 |
| 独立 Rust CLI 与桌面端共用维护核心 | 先提取业务执行和参数验证。CLI 直接执行，桌面端通过现有 Actix API 调同一核心。跨平台开发集中在平台适配层。**推荐。** |

```mermaid
flowchart LR
    A["adlinkctl CLI"] --> C["共享 Rust 维护核心"]
    B["Tauri / 网页"] --> H["Actix API"] --> C
    C --> D["Windows 适配"]
    C --> E["Linux 适配"]
    C --> F["计划 / 目录配置 / 历史"]
    D --> G["现有 PowerShell 脚本、Windows API"]
    E --> I["Linux 原生接口及发行版工具"]
```

共享核心负责任务 ID、参数验证、能力检查、任务顺序、结果与事件、计划持久化和执行记录。Windows 适配负责现有 PowerShell 脚本及 Windows API 调用。CLI 负责参数、终端显示和退出码。Actix 负责 HTTP 与本机访问约束。自选任务和仪表盘执行逐步改用同一核心，现有独立页面 API 保持兼容。

实现从 `backend/src/lib.rs` 开始。将 CLI 定为单独的 console 子程序 `backend/src/bin/adlinkctl.rs`，用 Cargo 功能控制命令行解析、Web 和桌面栈。现有 `cargo run --locked` 和 `cargo run --locked --features desktop` 继续可用。构建脚本只在 Web/桌面构建时检查前端资源。Win32 API 与 PowerShell 查找留在 Windows 适配内部。

## 拟定命令与覆盖范围

以下命令均为拟定接口。在 Windows 可调用同名的 `adlinkctl.exe`。

| 功能 | 示例 |
|---|---|
| 本机与实时监测 | `adlinkctl system info --json`、`adlinkctl monitor resources --watch 2s`、`adlinkctl monitor hardware --json` |
| 驱动 | `adlinkctl driver list`、`adlinkctl driver catalog --model IMB-C47 --os windows-11`、`adlinkctl driver backup --inf oem12.inf --output "C:\DriverBackup"`。覆盖官网下载、离线包安装和 INF 导入。备份多项时可重复传 `--inf`。 |
| 补丁 | `adlinkctl patch list --installed`、`adlinkctl patch list --available`、`adlinkctl patch install --offline "D:\WinPatches" --yes`。在线安装按选定更新 ID，缓存备份保留 Windows 返回的不可用状态。 |
| 电源与系统设置 | `adlinkctl power status`、`adlinkctl power mode high-performance --yes`。覆盖已接通的 USB、睡眠、休眠和回滚，以及网卡节能操作、防火墙、自动更新和 Defender 的已提供能力。 |
| 故障诊断 | `adlinkctl diagnostic scan --days 7 --json`、`adlinkctl diagnostic export --days 7 --output "D:\Diagnostics"`。导出命令在同一进程内扫描并导出，默认生成报告和结构化数据，转储文件单独显式选择。 |
| 计划和自选任务 | `adlinkctl task list --json`、`adlinkctl task run driver_inventory patch_installed`、`adlinkctl plan run --default --dry-run`、`adlinkctl plan run --file factory.json --yes --json`。同一用户的 CLI 与桌面端共享默认计划。 |
| 配置与历史 | `adlinkctl config show --json`、`adlinkctl history list --json`。覆盖路径保存、恢复默认及日志导出。 |

命令行路径替代 UI 的文件与文件夹选择。官网凭据使用隐藏输入或显式标准输入。计划文件、历史、进程参数及日志只保存非凭据字段。

## 批处理约定

- `--json` 的标准输出是一个结果对象，包含 `schema_version`、`success`、`error_code`、`message`、`data`。进度与提示写到标准错误。监测的 `--watch --json` 每一行是独立 JSON。
- 查询直接运行。执行会改变系统状态的任务时，交互终端显示简短确认，无人值守环境用 `--yes`。确认文案在处理需要接受许可条款的安装任务时明确其含义。需要重启时输出提示及结构化字段，由调用方安排。
- `plan run --dry-run` 只解析和预检，列出任务顺序、能力、必填参数及执行路径。旧计划 `{"tasks":["driver_inventory"]}` 继续可用，已保存的空计划保持空计划。新格式在确有任务参数需求时引入版本字段。
- 对已知但当前不可执行的任务，预检报告原因并默认拒绝执行整批。调用方明确传入 `--skip-unavailable` 时执行可用项，把跳过计入部分完成。参数错误及未知任务在执行前返回。运行中的单项失败默认继续，`--fail-fast` 可提前结束。
- 退出码约定为 `0` 成功、`2` 参数或计划无效、`3` 权限不足或未确认、`4` 平台或功能不可用、`5` 执行失败或部分完成、`6` 同机已有维护写操作。批处理依据退出码和 `error_code`，允许硬件或系统只提供部分指标。
- CLI、桌面和 Web 的系统写操作共用本机跨进程互斥。批量任务逐项报告，记录已完成、失败、跳过和重启提示。取消时先停止派发新任务，仍在运行的安装程序按平台可安全实现的方式结束或等待完成。

## Linux 扩展

命令名称、共享任务 ID、结果格式和退出码随 CLI 一起稳定。用能力清单反映平台、发行版和实际可用能力。Windows INF、Windows Update、注册表、Windows 事件日志等任务在 Linux 返回明确的不支持状态。跨平台计划可用能力预检发现差异。

建议先支持 Ubuntu 24.04 LTS x64，先跑系统信息、实时资源、计划验证和本地日志，再按实际工控机发行版接入包管理、硬件健康和诊断导出。发行版和架构的正式支持范围以实机或发布测试为准。Linux 路径和配置通过本机路径与 XDG 目录解析。Linux CLI 构建不需要 Windows SDK、PowerShell、Tauri 或前端资源。

Windows 可提供两种同版本交付。桌面 MSI 包含两个程序及共享脚本，供已有桌面用户使用。独立 CLI ZIP 包含同一命令行程序和维护脚本，面向产线及纯命令行设备，附 SHA-256。Windows 版的离线能力以本地资源为准，官网驱动和在线更新仍需网络。
