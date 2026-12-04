# ADLINK CLI 实现计划（评审稿）

> 实施按步骤推进，每一阶段交付可从命令行验证的行为。

**目标**　交付覆盖主要维护操作的 Windows 原生 CLI，并为 Linux 提供独立构建和能力扩展入口。

**架构**　CLI 和 Actix 复用同一个 Rust 维护服务。Windows 和 Linux 各自绑定原生实现。优先保留现有 API、脚本和计划格式。

**技术**　Rust、Serde、现有 Actix 与 Tokio、Windows PowerShell 5.1、Windows API。CLI 参数解析建议用编译到二进制的 Clap。

**设计**　[ADLINK 命令行维护工具设计](../specs/2026-12-04-native-cli-design.md)

## 阶段一　独立构建和只读命令

- [x] 在 `backend/Cargo.toml` 与 `backend/build.rs` 拆开 CLI 与 Web 桌面构建条件，新增 `backend/src/lib.rs` 和 `backend/src/bin/adlinkctl.rs`。明确默认运行目标，保留原有桌面和 Web 启动命令。
- [x] 先验证 `adlinkctl --help`、`--version` 及 `task list --json`。测试帮助不启动服务，标准输出能被 JSON 解析器直接读取，非法参数返回 2。
- [x] 将系统信息和 Windows 实时采样接到共享服务。Windows ARM64 与 x64 构建已通过。本机 ARM64 环境分别运行原生和 x64 版本，验证系统信息、驱动清单、电源状态和监测。
- [x] 从不含前端文件的源码副本通过 Windows ARM64 与 Linux x64 的 CLI `cargo check`。Linux 链接及运行验收纳入阶段五。

## 阶段二　共享单项维护与诊断

- [ ] 迁移 `backend/src/api/script.rs` 中的业务执行到共享服务，沿用 `ScriptExecutor`。通过类型化参数与固定任务映射复用驱动、补丁、电源和已支持系统设置的处理。测试 CLI 与 API 对同一输入返回一致的任务结果与错误码。
- [ ] 为系统写操作实现 Win32 跨进程互斥，验证两个进程竞争时只有一个取得执行权，接口失败后能重新获取。默认先用替身脚本验证权限拒绝、错误和重启提示。校验路径含空格、Unicode 和空参数的行为。
- [ ] 接入 `diagnostic scan` 与 `diagnostic export`，复用 `backend/src/diagnostic/scans.rs` 和 `export.rs`。测试 ZIP 可离线打开、默认不带转储、导出失败清理未完成文件。测试官网凭据不进入参数回显、结果和历史。

## 阶段三　共享执行计划、目录和历史

- [ ] 将 `frontend/src/optimization.ts` 的任务顺序、可用性与逐项结果逐步迁入 Rust。保留默认计划与自选任务的入口。通过 JSON/流式事件让终端和网页接收进度。
- [ ] 将 `backend/src/api/plan.rs` 和 `settings.rs` 的文件访问提到共享层，复用 Windows 现有目录与数据格式。验收同账户从 UI 保存、CLI 读取，反向操作亦可。验证空计划、版本不匹配、未知任务和两入口并发写历史。
- [ ] 加入 `plan validate`、`plan run --dry-run`、从文件与默认计划运行、`--skip-unavailable` 和 `--fail-fast`。测试预检没有系统写入，缺参数不会开始整批，失败和跳过的最终退出码与日志一致。

## 阶段四　Windows 打包与交付

- [ ] 从同版本源代码构建 ARM64 和 x64 的 CLI ZIP 与桌面 MSI。MSI 的 WiX 清单加入 console 程序，两个程序共享现有脚本。更新使用指南的旧 Python 命令和产线示例。
- [ ] 在 ARM64 Windows 与原生 x64 Windows 上检查退出码、Unicode 路径及脱离 HTTP 服务运行。在目标 Windows 10/11 上按现有验收矩阵完成只读查询、计划试跑和一份受控实际写操作。验证离线 ZIP 和 MSI 无需另装运行库，记录版本、架构和 SHA-256。

## 阶段五　Linux 首批能力

- [ ] 实现 Linux 适配的系统信息、资源读数、平台能力与本地目录。建议验收基线为 Ubuntu 24.04 LTS x64，先验证实际读数及无 GUI 构建，再确定 ARM64 与其他发行版范围。
- [ ] 使用同一 CLI JSON 契约测试计划预检、日志导出和不支持的 Windows 任务。由现场设备需求决定后续包管理和诊断的接入顺序。

## 首个可交付版本

阶段一可作为可运行的只读预览。阶段二和三完成后才达到主要 UI 操作和产线执行计划的覆盖目标。阶段四完成后交付 Windows 安装和独立命令行包。阶段五验证 Linux 的扩展接口与首批能力。
