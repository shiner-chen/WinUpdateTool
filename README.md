# ADLINK 工控机维护工具

面向 Windows 工控机的维护工具，提供电源管理、系统补丁、驱动管理、系统监测、故障诊断和执行计划。前端使用 TypeScript、React 和 Vite，Rust 后端通过 Actix Web 提供本地界面与 API，并调用 Windows PowerShell 管理本机。桌面版使用 Tauri，可打包为 ARM64 或 x64 MSI。

## 搭建 Windows 编译环境

| 工具 | 安装要求 |
| --- | --- |
| Windows 10 或 11 | 使用 Windows PowerShell 5.1 执行下文命令 |
| Git | 获取项目源码。[下载 Git for Windows](https://git-scm.com/download/win) |
| Node.js 24 LTS | 按构建机架构安装。安装包随附 npm，下文使用 `npm.cmd`。[下载 Node.js](https://nodejs.org/en/download) |
| Visual Studio Build Tools | 在 Visual Studio Installer 中选择「使用 C++ 的桌面开发」，并安装 Windows 10 或 11 SDK、目标架构对应的 MSVC 工具。使用 VS 2022 时选 v143。[下载 Build Tools](https://visualstudio.microsoft.com/downloads/) |
| Rustup | 安装与构建机架构匹配的 Rust stable MSVC 工具链。[安装 Rust](https://rustup.rs/) |
| Microsoft Edge WebView2 | 开发时运行 Tauri 桌面窗口使用系统已安装的 WebView2。打包所需的固定版运行时见下文。[下载 WebView2](https://developer.microsoft.com/microsoft-edge/webview2/#download-section) |

在 Visual Studio Installer 的「单个组件」中，按要生成的程序架构选择 C++ 工具。

| 目标 Windows | 安装的 MSVC 组件 | Rust 目标 |
| --- | --- | --- |
| ARM64 | MSVC C++ ARM64 生成工具 | `aarch64-pc-windows-msvc` |
| x64 | MSVC C++ x64/x86 生成工具 | `x86_64-pc-windows-msvc` |

ARM64 Windows 可以编译 x64 版。同时构建两个架构时，安装两套 MSVC 目标组件和 Windows SDK。Rustup 的宿主工具链按**构建机**架构选择，`rustup target add` 按**产物**架构添加目标标准库。

安装后打开新的 Windows PowerShell，从仓库根目录执行以下命令。两条 `rustup toolchain install` 按当前 Windows 架构选一条。若之前使用过 GNU 工具链，进入 `backend` 后通过 `rustup show` 确认当前使用的是 `stable-…-pc-windows-msvc`。

```powershell
cd backend
# ARM64 Windows
rustup toolchain install stable-aarch64-pc-windows-msvc --profile minimal
# x64 Windows
rustup toolchain install stable-x86_64-pc-windows-msvc --profile minimal
# 只构建一种架构时，可仅添加对应目标
rustup target add aarch64-pc-windows-msvc x86_64-pc-windows-msvc
rustup show
rustc -Vv
cargo -V
node -v
npm.cmd -v
cd ..
```

## 编译前端

从仓库根目录执行。Vite 会生成 `frontend/dist/app.js` 和 `frontend/dist/app.css`，Rust 编译时会将它们嵌入 EXE。修改前端后，重新运行 `npm.cmd run build`，再重新编译或启动后端。

```powershell
cd frontend
npm.cmd ci
npm.cmd run build
cd ..
```

## 从源码运行

在 `backend` 目录执行以下命令。安装 MSI 前可以用这些方式验证功能。

| 模式 | 启动命令 | 如何访问 |
| --- | --- | --- |
| Tauri 桌面 | `cargo run --locked --features desktop` | 启动后自动打开桌面窗口 |
| 浏览器 | `cargo run --locked` | 打开 `http://127.0.0.1:3000/` |

浏览器模式可用以下只读命令确认后端能查询本机电源状态。

```powershell
curl.exe http://127.0.0.1:3000/api/v1/system/status
```

安装补丁或驱动、备份或导入驱动、修改电源设置时，请从以管理员身份启动的 Windows PowerShell 运行程序。若使用自定义构建输出目录时遇到「脚本不存在」，可在 `backend` 中指定仓库的脚本目录，再启动程序。

```powershell
$env:SCRIPTS_DIR = (Resolve-Path -LiteralPath ..\scripts).Path
cargo run --locked --features desktop
```

## 编译 Release EXE

先完成前端构建，再从仓库根目录进入 `backend`。按发布架构执行对应的构建命令。

```powershell
cd backend
cargo build --release --locked --features desktop --target aarch64-pc-windows-msvc
cargo build --release --locked --features desktop --target x86_64-pc-windows-msvc
```

默认可在 `backend/target/<Rust 目标>/release/adlink-maintenance-tool.exe` 找到 EXE。两种 MSVC 目标均静态链接 Visual C++ CRT。若直接分发 EXE，将项目根目录下的 `scripts/`、`tools/` 和 `支持产品.psd1` 与 EXE 放在同一目录。存储健康通过随包的 `tools/smartmontools/` 补充 SMART 读数。部分磁盘需要以管理员身份运行才能访问 SMART。桌面窗口可使用系统 WebView2，也可将同架构的固定版运行时放到 EXE 同目录的 `WebView2/`，使 `WebView2/msedgewebview2.exe` 位于该目录根层。

### 生成 Windows x64 轻量便携包

在仓库根目录运行 `./installer/build-portable.ps1`，生成 `dist/AdlinkMaintenanceTool-Portable-x64.zip`。可用 `-OutputDirectory` 指定输出目录。已有 x64 Release 桌面程序和 CLI 时，可加 `-SkipBuild` 复用。依赖均已缓存时，可用 `-Offline` 构建。

完整解压后运行 `adlink-maintenance-tool.exe`。默认使用目标机上已安装的 Evergreen WebView2 Runtime。

要在便携包中附带运行时，将已解压的 x64 WebView2 目录传给 `-WebView2Directory`。加上 `-TrimWebView2Locales` 时，包内仅保留简体中文、繁体中文、美式英语和英式英语的语言资源。打包脚本保留输入目录和原始压缩包。微软的固定版本分发说明以完整 CAB 内容为准，裁剪包应在目标 Windows 环境验证。Windows 10 的运行时目录权限命令见包内使用说明。

```powershell
.\installer\build-portable.ps1 -WebView2Directory 'C:\Build\WebView2' -TrimWebView2Locales
```

便携 ZIP 与 MSI 均按 `tools/manifest.json` 的目标平台选择第三方工具，并校验文件 SHA-256。`-PresentMonExecutable` 只适用于包含 x64 传感器组件的构建。包内 `tools/manifest.json` 列出此次实际分发的第三方工具。目录和 Linux 扩展约定见[跨平台工具管理](docs/superpowers/specs/2026-12-10-cross-platform-tools-design.md)。

### 健康检查

在侧栏打开「健康检查」，或运行 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\health\check.ps1`。CPU 温度采集使用独立传感器程序。构建 x64 组件需要 .NET 10 SDK。生成组件后将同一个目录传给便携包或 MSI 打包脚本的 `-SensorsDirectory`。常规检查只读，若随包提供官方 PawnIO 2.2.0 安装程序，页面会在缺少驱动时提供独立安装按钮。客户也可以从 PawnIO 官网获取安装器。随包传感器组件仅提供 x64 版本。采用 ARM64 或省略传感器组件的构建仍可运行其余检查。

```powershell
.\installer\build-sensors.ps1 -OutputDirectory .\backend\target\health-sensors-x64
.\installer\build-portable.ps1 -SensorsDirectory .\backend\target\health-sensors-x64
```

`-PawnIoInstaller` 可接收官方 2.2.0 安装程序。构建脚本会核对哈希与 Authenticode 签名。用于客户分发时，按所用 PawnIO 安装程序的授权处理随包分发。

### 运行测试

生成前端产物后，从仓库根目录执行。Rust 测试使用当前构建机的目标架构。

```powershell
cd frontend
npm.cmd test
cd ..\backend
cargo test --locked --features desktop
cd ..
```

## 编译和试用原生 CLI

只读预览版 `adlinkctl` 可在 Windows 命令提示符和 PowerShell 中运行。编译需要上文的 Rust MSVC、C++ 生成工具和 Windows SDK。CLI 单独构建和运行，可直接调用随程序提供的 PowerShell 脚本与 Windows API。

从仓库根目录执行。将 `aarch64-pc-windows-msvc` 换成 `x86_64-pc-windows-msvc` 可编译 x64 版。

```powershell
cd backend
cargo build --release --locked --no-default-features --features cli --bin adlinkctl --target aarch64-pc-windows-msvc
$cli = '.\target\aarch64-pc-windows-msvc\release\adlinkctl.exe'
& $cli --help
& $cli system info --json
& $cli power status --json
& $cli driver list --json
& $cli patch list --installed --json
& $cli monitor resources --watch 2s --json
```

`task list --json` 查看任务清单和当前支持状态。`monitor hardware` 查询硬件健康，`patch list --available` 通过 Windows Update 查询可用补丁。连续监测按 Ctrl+C 停止。`--json` 将结果写到标准输出，带 `--watch` 时每行输出一个独立 JSON 对象。脚本进度写到标准错误。退出码 `0` 表示成功，`2` 表示参数错误，`3` 表示权限不足，`4` 表示平台尚未接入，`5` 表示执行失败。

从源码目录测试时，CLI 会查找项目的 `scripts/`。复制 EXE 到其他目录时，将 `scripts/` 与 EXE 放在同一目录。CLI 运行时使用 Windows PowerShell 5.1，不需要启动桌面应用或 HTTP 服务，也无需 Node.js、Python、WebView2 或 Visual C++ 运行库。

## 构建 Windows MSI

1. 安装 WiX Toolset 5，确认能从命令行调用 `wix.exe`。[WiX 5.0.2 下载](https://github.com/wixtoolset/wix/releases/tag/v5.0.2)
2. 从微软下载要打包架构的 WebView2 Fixed Version CAB，解压到本地。将运行时文件放入 `-WebView2Root` 下的架构子目录。每个目录根层应直接包含 `msedgewebview2.exe`，并保留同一 CAB 中的其他文件。[WebView2 下载](https://developer.microsoft.com/microsoft-edge/webview2/#download-section)

```text
C:\Build\WebView2\
├── arm64\
│   └── msedgewebview2.exe
└── x64\
    └── msedgewebview2.exe
```

从仓库根目录执行以下命令。将示例中的 WiX 路径和运行时目录改为实际位置。脚本会安装前端依赖、编译前端和 Tauri EXE，再将对应架构的 EXE、PowerShell 脚本、机型配置、smartmontools 及 WebView2 打入 MSI。[打包脚本](installer/build-msi.ps1)

```powershell
.\installer\build-msi.ps1 -Architecture arm64,x64 `
  -Wix 'C:\Tools\WiX\wix.exe' `
  -WebView2Root 'C:\Build\WebView2' `
  -OutputDirectory '.\dist'
```

只打包一个架构时，使用 `-Architecture arm64` 或 `-Architecture x64`，并准备相应运行时。WiX 已加入 `PATH` 时可省略 `-Wix`。npm 与 Cargo 所需依赖已缓存时，可加 `-Offline` 执行离线打包。

输出文件为 `AdlinkMaintenanceTool_v<版本>_arm64.msi` 和 `AdlinkMaintenanceTool_v<版本>_x64.msi`，版本取自 `backend/Cargo.toml`。默认输出到 `dist/`，同名包会被覆盖。可用以下命令计算校验值。

```powershell
Get-ChildItem -LiteralPath .\dist -Filter *.msi | Get-FileHash -Algorithm SHA256
```

Cargo 在本机缓存中保存编译中间文件，打包脚本在 Windows 临时目录暂存 EXE 和 MSI。磁盘空间有限时，打包前检查 Windows 系统盘和输出盘的可用空间。在 Parallels 中使用 macOS 共享目录时也要检查 macOS 的可用空间。[构建与临时文件清理](CLAUDE.md#构建与临时文件清理)

## 安装和使用

按目标机 Windows 架构选择 MSI，安装后从开始菜单打开 **ADLINK Maintenance Tool**。MSI 随包交付固定版 WebView2，目标机可以离线安装，无需另装 Rust、Node.js、Python、Visual C++ 运行库或 WebView2。在线查询和下载补丁或驱动需要联网。维护操作需要提权时，从开始菜单选择「以管理员身份运行」。默认日志位于 `%LOCALAPPDATA%\ADLINK Maintenance Tool\Logs`。

- **系统补丁**可查询和勾选在线更新，也可安装本地 MSU 或 CAB。离线补丁默认读取 `C:\WindowsPatches`，可点击「浏览」选择其他目录。
- **驱动管理**支持按机型和 Windows 版本查询官网目录，以及勾选驱动下载。下载默认保存到 `%LOCALAPPDATA%\ADLINK Maintenance Tool\Drivers`。「安装离线驱动包」可以选择下载目录批量安装，「导入驱动」适用于备份或已解压的 INF 目录。
- **故障诊断**可扫描最近 7、30 或 90 天的记录，按类别或日期筛选，查看故障前的补丁及驱动变更，并导出包含离线 HTML 与 JSON 的 ZIP 诊断包。

### 使用原有 PowerShell 脚本

从仓库根目录可直接使用 `WinUpdateTool.cmd`。离线模式默认读取脚本同级的 `WinPatches/` 与 `Drivers/`。

| 命令 | 功能 |
| --- | --- |
| `.\WinUpdateTool.cmd` | 执行全量优化 |
| `.\WinUpdateTool.cmd -Patch` | 安装离线补丁 |
| `.\WinUpdateTool.cmd -USB` | 优化 USB 和睡眠设置 |
| `.\WinUpdateTool.cmd -Driver` | 安装离线驱动 |
| `.\WinUpdateTool.cmd -Driver -Online` | 在线下载和安装驱动 |
| `.\WinUpdateTool.cmd -Rollback` | 回退 USB 和睡眠设置 |

通过 `-PatchPath` 或 `-DriverPath` 可指定其他本地包目录。[脚本使用说明](CLAUDE.md#使用方式)

## 项目结构

| 路径 | 内容 |
| --- | --- |
| `frontend/` | TypeScript、React 页面及前端构建配置 |
| `backend/` | Rust 后端、Tauri 桌面入口及 Cargo 配置 |
| `scripts/` | Windows PowerShell 维护脚本 |
| `installer/` | WiX 安装包定义和打包脚本 |
| `tests/` | PowerShell 测试 |
| `docs/` | 产品、接口、使用及实现计划文档 |

早期开发原型保留在 `frontend/web-ui*.html`、`backend/mock_api_server.py` 和 `cli/maintenance_cli.py`。Python 客户端与 Mock 服务仅用于原型开发。

[产品需求](docs/PRD-工控机维护工具.md) · [API 设计](docs/API-设计文档.md) · [使用指南](docs/使用指南.md) · [实现计划](docs/实现计划.md)
