# 系统监测页实施计划

> 实施人员按任务依次执行并独立验收。协作执行可使用 `superpowers:executing-plans` 或 `superpowers:subagent-driven-development`。

**目标**　交付按截图布局呈现的 15 张实时图、定时录制、桌面悬浮窗、可选 FPS 跟踪，以及健康检查中的完整逐盘 SMART。

**架构**　React 和 Canvas 负责展示。Rust 负责本机路由、进程生命周期及桌面窗口。独立采集程序、PowerShell 和工具插件负责读取、关联、判定、录制和报告。

**技术栈**　React、TypeScript、Canvas、Rust/Actix Web、Tauri/WebView2、.NET 10、Windows PowerShell 5.1、PDH、LibreHardwareMonitor、smartctl、可选 PresentMon。

**设计**　[已确认的系统监测设计](../specs/2026-12-10-system-monitor-design.md)。截图为 Windows 文档目录的 `系统监测图.png`。

**开发分支**　`feature/hardware-diagnostics`，继承 `feature/health-check` 的健康检查提交 `752a2fe`。后续压力测试页在同一分支独立立项，复用通用监测协议。开发使用现有隔离工作树。

## 通用约束

- 延续浅色主题和中文界面。采集为只读操作，PawnIO 安装由用户触发，FPS 默认关闭。
- 保留 `adlink-sensors read`、`adlink-sensors sample-cpu`、`adlinkctl monitor resources`、`adlinkctl monitor hardware` 和健康检查既有入口、字段、退出行为。已有 Rust 采集实现随兼容切换迁移。
- 统一时间戳、指标单位、设备标识和来源。用 `null` 表示无读数，真零保留。大整数沿用十进制字符串。运行状态与读数分开传递。
- 在合入每项改动前运行该阶段测试，避免将打包依赖与功能测试混在一起。功能阶段可独立验收。发布验收包含 x64 和 ARM64 基础能力、兼容性和硬件限制记录。

## 路径及接口约定

| 职责 | 文件 |
| --- | --- |
| 独立采集器和命令协议 | 修改 `tools/sensors/Program.cs` 和 `tools/sensors/AdlinkSensors.csproj`，添加 `tools/sensors/Monitoring/Protocol.cs`、`MonitorSession.cs`、`WindowsResources.cs`、`HardwareSensors.cs`、`StorageDetails.cs`、`CaptureSession.cs`、`CaptureReport.cs`、`PresentMonTracker.cs` |
| Rust 本机接口和生命周期 | 添加 `backend/src/api/monitor.rs`、`backend/src/services/monitor_process.rs`，接入 `backend/src/api/mod.rs`、`backend/src/services/mod.rs`、`backend/src/web.rs`。兼容切换涉及 `backend/src/api/system.rs`、`backend/src/maintenance/mod.rs`、`backend/src/bin/adlinkctl.rs` |
| 页面和图表 | 修改 `frontend/src/monitor/MonitorPage.tsx`、`monitor.css`，添加同目录 `telemetry.ts`、`LiveMetrics.tsx`、`chart.ts`、`chart.test.ts`、`CaptureControls.tsx`、`MonitorOverlay.tsx`、`FpsControls.tsx`。移除重复的资源与硬件详情，图表展示来源与状态 |
| 窗口、采集脚本和部署 | 接入 `backend/src/desktop.rs` 及相应 Tauri 权限文件。复用 `scripts/system/monitor.ps1` 和 `scripts/health/sensors.ps1`。更新 `installer/build-sensors.ps1`、`build-portable.ps1`、`build-msi.ps1`、`MaintenanceTool.wxs` 和 `README.md`。添加 `tools/presentmon/README.md` 与版本元数据 |
| 验证 | `tools/sensors/tests/MonitorChecks.csproj` 作为可执行的 .NET 验证工具，复用 Node 内置测试执行图表模型，Rust 使用现有 Actix 测试模式，脚本及实机验证放到 `tests/monitor/`。SDK 主项目排除测试源码 |

`adlink-sensors monitor` 采用 UTF‑8 NDJSON 双向协议。请求 `{version:1,id,action,args}`，响应 `{version:1,id,ok,data,error}`。每行一个 JSON，标准输出专用于协议，诊断走标准错误。未知版本或动作返回协议错误。`ready` 握手声明可用源。退出或 EOF 关闭本进程拥有的子进程。

```ts
type ReadingStatus = 'warming_up' | 'read' | 'unavailable' | 'denied' | 'timeout' | 'standby' | 'stale' | 'failed';
type Reading = {
    metric_id: string; device_id: string; value: number | null; unit: string;
    source: string; sampled_at_ms: number | null; status: ReadingStatus;
};
type TimeWindow = { start_ms: number; end_ms: number };
type MetricSeries = { metric_id: string; device_id: string; samples: Reading[] };
type CaptureState = 'idle' | 'running' | 'writing' | 'complete' | 'stopped' | 'interrupted' | 'export_failed';
type MonitorAction = 'snapshot' | 'consumer.renew' | 'consumer.release' | 'refresh' |
    'capture.start' | 'capture.stop' | 'capture.export' | 'fps.targets' | 'fps.configure' |
    'overlay.preferences.get' | 'overlay.preferences.set' | 'shutdown';
```

`GET /api/v1/monitor/snapshot?window=live|capture` 只读。`POST /api/v1/monitor/commands` 接收固定命令和参数。快照返回 `sequence`、`sampled_at_ms`、`window`、`readings`、`series`、`devices`、`capture` 和 `fps`。`window` 为 `TimeWindow`，`series` 为 `MetricSeries[]`。`capture` 包含状态、录制 ID、期限和统计信息。主页面与悬浮窗有各自的消费租约，每 3 秒续租，10 秒无续租后过期。采集器仅在存在活跃租约、录制或 FPS 跟踪时继续需要的采样。录制文件操作按录制 ID 和允许的格式路由，路径由本机程序解析。保持 `/api/v1/system/performance` 和 `/api/v1/system/monitor` 的兼容接口。

## 任务 1　采集协议与进程管理

- [ ] 新增协议与进程管理。使用受控回显进程验证握手、请求 ID、超时、并发启动只产生一个工作进程、跨来源请求拒绝，以及关闭后子进程退出。用现有 `is_local_request` 和脚本执行器的进程管理模式接入；请求以固定程序路径启动，退出时清理进程树。
- [ ] 实现 `snapshot`、`consumer.renew`、`consumer.release`、`refresh` 和 `shutdown`。保留当前监听地址与权限检查。用可控时钟测试两个消费方交替续租，确认关闭其中一个窗口后另一方仍有数据，租约到期可停止闲置采集。
- [ ] 在 `backend` 运行 `cargo test --locked --features desktop,cli monitor`。用两次并发快照请求实测只启动一个子进程，终止子进程后下次请求可恢复。

## 任务 2　资源计数器与兼容接口

- [ ] 在 `WindowsResources.cs` 移植 `backend/src/maintenance/performance.rs` 的资源采样行为。使用英文 PDH 计数器路径，取得 CPU 利用率与磁盘活动。通过 Win32 读取内存、系统卷和网卡计数。速率按真实经过时间，用稳定网卡标识计算差值，忽略重置计数。调用失败保持 `null`，只改变相关指标状态。
- [ ] 验证计数器首样本预热、下一样本有效。夹具包含两张网卡、消失的接口和网卡重置。对比新旧 JSON 的 `cpu_pct`、`memory`、`disk_pct`、`system_volume`、`network`、`warming_up` 和时间字段。通过后将兼容路由和 CLI 切换到独立程序；仅在确认没有调用方时移除旧采集路径。
- [ ] 运行 `dotnet run --project tools/sensors/tests/MonitorChecks.csproj -- resources`。在 IMB-C47 采样空闲及有负载场景，核对任务管理器，使用 `adlinkctl monitor resources --json` 和 `adlinkctl monitor resources --watch 2s --json` 验证一次读取及连续输出。

## 任务 3　传感器、GPU 和逐盘 SMART

- [ ] `HardwareSensors.cs` 以稳定硬件 ID 与明确传感器语义关联 CPU 封装、GPU 核心与热点、显存结温、VRM 和风扇。LHM 按约 1–2 秒采集；盘温使用可靠的轻量来源。Windows GPU Engine 先按适配器、物理节点和引擎聚合，再取最忙引擎；有经过验证的 NVIDIA 驱动工具时作为独立后备。
- [ ] `StorageDetails.cs` 使用现有 `scripts/system/monitor.ps1`、Windows 存储可靠性及 smartctl 数据，迁移 `backend/src/maintenance/storage_health.rs` 和 `smartctl.rs` 中仍需的 NVMe 与型号规则。约 60 秒或手动刷新，避免唤醒待机盘。独立超时，保留逐盘完整原始精度及采集状态。保留旧 `/system/monitor` 和 CLI 串流字段。与健康检查用同一硬件访问约定，采样身份及有效时长满足时复用已有数据。
- [ ] 使用双 GPU、同型号双盘、休眠、权限不足、真实 0 RPM 与 NVMe 大计数夹具。分别运行 `dotnet run --project tools/sensors/tests/MonitorChecks.csproj -- hardware` 和 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/health/verify.ps1`。实测慢 SMART 查询期间图表持续收到资源样本。

## 任务 4　系统监测页面与实时图表

- [ ] 在 `telemetry.ts` 解析共享快照并管理页面消费租约。页首显示机型、CPU、内存、GPU、系统及网卡链路，按设计布置控制区与详细数据。逐步接入各控制功能。页面提供暂停实时显示及立即刷新。
- [ ] 新建 `LiveMetrics.tsx` 绘制 15 张卡，按设计的颜色和量程展示当前值、单位、纵轴刻度、网格、曲线及面积。沿用 Canvas 的 ResizeObserver 和 DPR 处理。`chart.ts` 处理 `rangeFor`、`splitSegments`、`bucketExtrema`，使用毫秒时间戳。断线同时切断面积。一个共享游标同步各卡，支持键盘移动，以及访问该时刻的数据来源。GPU 或磁盘切换后按设备身份取历史。
- [ ] 在 `chart.test.ts` 使用 `{t:0,v:0}`、`{t:1000,v:null}`、`{t:2000,v:120}` 三个样本，断言 `splitSegments` 产生两个单点段，`rangeFor` 保留 0 并覆盖 120。增加乱序、时间缺口、峰谷和窄窗用例。运行 `node --experimental-strip-types --test frontend/src/monitor/chart.test.ts`。
- [ ] 在 `frontend` 运行 `npm test` 和 `npm run build -- --configLoader runner`。在宽屏、1180 px 常规窗口及 760 px 窄窗验证自适应，并复查高 DPI、15 张卡的排序、两种时间视图和共享游标。

### 已确认的界面和巡检调整

- [x] 扩展 `LiveMetrics.tsx`，使用 `memory_usage`、`disk_usage`、`network_receive` 和 `network_send` 绘图。网络两条序列共享纵轴和游标。容量使用采集快照，兼容模式从既有资源接口产出同一图表结构。
- [x] 精简 `MonitorPage.tsx`，移除「资源与硬件详情」和周期性详情请求。保留磁盘温度图和指标来源。
- [x] 在 `Program.cs` 和 `Monitoring/StorageDetails.cs` 提供一次性存储采集入口。`scripts/health/checks.ps1` 复用结果，保留巡检既有字段，并补充指标及来源。采集器不可用时使用现有巡检路径。`frontend/src/health/main.tsx` 展示逐盘信息，报告沿用巡检详情。
- [x] 在 `tests/health/verify.ps1` 验证大整数、零值、异常和缺测状态，以及报告字段。在桌面验证十五张图表、网络双线、巡检逐盘详情和导出。

本机 x64 便携版已验证十五张图表、实时及录制窗口中的四组资源序列、逐盘 SMART 的 18 项带来源读数，以及 HTML、文本和 JSON 报告。测试硬盘使用 Windows 存储可靠性与 smartctl 数据。

## 任务 5　定时录制与离线报告

- [ ] 在 `CaptureSession.cs` 实现 `capture.start`、`capture.stop` 和 `capture.export`。允许 1、5、15、30、60 分钟，默认 5 分钟。用单调时钟控制期限和进度，用原始采样时间戳写入记录。每次录制有独立 ID 并定期刷盘，启动恢复不完整的最后一轮，手动终止保存已录数据。
- [ ] `CaptureReport.cs` 从同一记录输出独立 HTML 及 CSV。汇总最小值、平均值、最大值和有效数据覆盖。HTML 表明来源并转义设备名，CSV 保留缺测与原始精度，防止设备名被电子表格解析为公式。默认输出到 Windows 文档目录的 `ADLINK Maintenance Tool\Monitor Reports`。界面按状态提供进度、打开和重新导出。
- [ ] 用注入时钟验证到期、提前停止、并发启动、写盘失败、进程中止恢复和重复导出。用 60 分钟合成夹具对比长窗口图表峰值、CSV 样本数和报告统计，随后在桌面运行一次 1 分钟真实录制及一次 60 分钟持续采集。

## 任务 6　桌面悬浮窗

- [ ] 接入 Tauri 独立本机窗口。创建或复用同一窗口标识，支持小、中、大和四角。用当前显示器工作区和缩放系数定位，按设置保持置顶及避免抢占焦点。浮窗新增独立租约，和主窗共享样本及录制状态。偏好由 `overlay.preferences.get/set` 保存到本机，指标选择立即更新。
- [ ] 验证浏览器模式的能力提示；桌面验证 100% 和 150% DPI、多屏、关闭再开、应用切页、改变指标和双向录制操作。四种位置均在工作区，通过主窗切走后悬浮窗仍有当前样本。

## 任务 7　可选 PresentMon 帧率插件

- [ ] 选用经过验收的官方控制台发布物。先以实机输出确认版本、列、权限和同名会话行为，再写入 `tools/presentmon/` 构建元数据及许可证。按固定路径调用，配置唯一会话名，关闭时只清理本工具启动的会话。
- [ ] `PresentMonTracker.cs` 实现 `fps.targets` 和 `fps.configure`。启用后才能启动采集，支持前台跟踪及手动选择 PID。目标退出或身份变化后重置采样，统计按目标和交换链隔离。输出当前 FPS、1% low、0.1% low、数据状态，并在原始列支持时提供动画误差、GPU busy、显示延迟和生成帧。FPS 采集和普通传感器使用各自的更新频率。
- [ ] 测试缺列、`NA`、样本不足、换进程、无权限、无插件和盘满。用一份固定 CSV 夹具验证 FPS 和低帧统计公式及逐帧报告一致。桌面验证禁用后采集进程退出，硬件趋势与录制继续工作。

## 任务 8　打包、回归与交付验证

- [ ] 更新便携 ZIP 和 MSI 文件清单。x64 随包部署独立采集器，根据授权及配置提供 PawnIO 与 PresentMon。ARM64 包验证基础资源和存储读数，缺架构组件时显示原因。保留程序解压后的相对路径调用。
- [ ] 按下列顺序构建。验证 `read`、`sample-cpu`、已有健康检查报告、监测 CLI 兼容接口、第三方依赖缺失及普通用户的降级流程。可选插件使用通过验收的配置单独复验。

```powershell
npm.cmd --prefix frontend test
npm.cmd --prefix frontend run build -- --configLoader runner
powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests/health/verify.ps1
Push-Location backend
cargo test --release --locked --features desktop,cli
Pop-Location
.\installer\build-sensors.ps1 -OutputDirectory .\backend\target\monitor-sensors-x64
.\installer\build-portable.ps1 -SensorsDirectory .\backend\target\monitor-sensors-x64
```

- [ ] 解压 ZIP 在 IMB-C47 验证 15 张图表、录制、悬浮窗和报告。另用带独显或 NVMe 的设备核对对应读数，完成 MSI 安装与 ARM64 可用功能核对。记录采样频率、资源占用和每种实测配置下的功能状态。按阶段提交代码和各自验收结果。
