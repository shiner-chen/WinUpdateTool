# 健康检查执行计划

实现分支为 `feature/health-check`。设计见 [健康检查页设计](../specs/2026-12-09-health-check-design.md)。

| 顺序 | 实现步骤 | 验收方法 |
| --- | --- | --- |
| 1 | 在 `scripts/health/` 建立检查入口、项目结果协议和原子快照。为各项目设置独立超时，使用文件锁限制跨进程并发。 | 检查初次启动的空状态、重复运行及中断恢复。 |
| 2 | 采集设备、BIOS、TPM、Secure Boot、微码、内存、ReBAR、激活、SMART、CPU 温度、系统卷空间和系统稳定性。 | 用已知样例核对设备问题码、授权版本、SMART 告警、128 位计数、空间门限及读取失败。 |
| 3 | 使用固定版本 LibreHardwareMonitor 构建 x64 独立采集程序，并提供独立的 PawnIO 安装操作。 | 在 IMB-C47 检查 CPU 温度，关闭可选组件后确认其余项目仍可完成。 |
| 4 | 从同一份快照生成 TXT、HTML 和 JSON 报告，持久化本机自动导出偏好。 | 核对报告结果、HTML 转义、三种格式下载、偏好保存和重启后的读取。 |
| 5 | 将固定动作接入 Rust 本机路由，在侧栏接入 React 健康检查页。 | 校验本机请求限制、逐项结果、进度及故障诊断入口。 |
| 6 | 更新便携 ZIP、MSI 文件清单和构建说明。 | 构建前端和 Rust，运行脚本验证，解压 x64 ZIP 验证脚本与组件路径。 |

## 本轮范围

x64 包可包含传感器程序。ARM64 保留原生检查，传感器的 ARM64 发布单独验证。当前实施保留读取到的 BIOS 和微码版本，逐型号版本基准需要 ADLINK 的固件资料。内存通道与 XMP/EXPO 缺乏可信数据时留空，ReBAR 缺乏可确认的 GPU 状态时显示「无法判定」。

## 验证入口

- `powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/health/verify.ps1`
- 在 `frontend` 下运行 `npm test` 和 `npm run build`。
- 在 `backend` 下运行 `cargo test --locked --features desktop,cli`。
- 在支持机型上打开侧栏「健康检查」，开始检查并导出三种格式。以普通用户复查权限不足时的结果。形式验收还包括无 PawnIO、NVMe、USB 桥接和 ARM64 的硬件组合，以及实际安装 MSI。

## 验证记录

2026 年 12 月 10 日在 IMB-C47 上解压 x64 便携包。通过本机 API 验证 12 项结果、24 条进度事件、快照回读、三种格式下载和外部来源请求拦截。桌面版能打开健康检查、加载结果并恢复自动导出选项。启用自动导出后，Windows 文档目录生成 HTML、TXT 和 JSON 报告。Rust 37 项、前端 3 项及 PowerShell 检查均通过。

本机已有 PawnIO。程序的驱动安装动作、MSI 安装和 ARM64 仍需实机验证。当前 x64 演示包包含传感器程序，PawnIO 安装器通过独立构建参数按需提供。
