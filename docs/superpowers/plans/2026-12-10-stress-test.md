# 压力测试页实施计划

> 任务按依赖关系执行。独立任务可按 `superpowers:subagent-driven-development` 执行，顺序任务可按 `superpowers:executing-plans` 执行。每项包含失败用例、实现和验收。

**目标**　交付 ADLINK 工控机维护工具的「压力测试」页，覆盖八项可验证负载、四个预设、任务控制、系统监测、历史和报告。

**架构**　React 呈现配置与结果。Rust 路由及管理进程。独立 .NET 控制器负责队列、负载适配、验证、恢复和报告，并复用现有 `adlink-sensors.exe`。Windows 诊断脚本提供事件证据。

**技术栈**　React、TypeScript、Tauri、Actix Web、.NET 10、PowerShell 5.1、Windows Job Object。负载独立部署，原生替代实现使用 .NET 硬件指令支持与 C++ 图形接口。

**设计**　[压力测试页设计方案](../specs/2026-12-10-stress-test-design.md) · `feature/hardware-diagnostics`。

## 约束与执行顺序

- 复用当前隔离工作树中的系统监测代码。保留工作树原有改动，按任务验证差异。
- 固定测试顺序为 `cpu`、`cache`、`ram`、`gpu`、`vram`、`disk`、`power`、`transient`。每项为 5、15 或 60 分钟，1–5 轮。控制器对请求重新校验。
- 单机只运行一个压力任务。切页不终止任务。退出桌面端时结束本实例拥有的任务和进程。
- 先核对上游引擎并定义接口。控制器、测试队列、页面、磁盘和报告均可用模拟负载并行开发，原生组件核查结果决定对应的适配器。转入替代实现时沿用同一协议和验收样例。
- x64 以八项可运行和可验证为发布验收目标。ARM64 按实际能力显示与打包，报告记录实际执行的架构、组件和设备。

## 共用接口

控制器通过 UTF-8 NDJSON 读写。启动握手声明 `version: 1` 和 `ready: true`。一行一个请求或响应。标准输出用于协议，标准错误记录诊断。路由层限定操作、输入长度、本机 Host 和写操作 Origin。后台运行在请求结束后继续。

```json
{"version":1,"id":1,"action":"preview","args":{"tests":["cpu","ram","gpu"],"duration_min":5,"cycles":1,"stop_on_fail":true,"auto_export":true,"disk_cap_bytes":"200000000000","gpu":{"target":"all","renderer":"rotate","ray_tracing":true,"error_check":true,"max_thermal":true},"transient":{"period_s":2,"duty":"symmetric"}}}
{"version":1,"id":1,"ok":true,"data":{"plan_id":"opaque-id","estimated_seconds":900,"phases":[],"unavailable":[]},"error":null}
```

| 本机接口 | 控制器动作 | 数据与行为 |
| --- | --- | --- |
| `GET /api/v1/stress/capabilities` | `capabilities` | 各测试、显卡与后端的可用状态、原因、组件版本、系统卷和空间。 |
| `POST /api/v1/stress/preview` | `preview` | 返回按固定顺序展开的阶段和不可用原因。每阶段含测试 ID、轮次、阶段 ID 和拟用设备。预检接受经过验证的设备标识。 |
| `POST /api/v1/stress/start` | `start` | 提交 `plan_id` 和 `accept_unavailable`。重新核对设备、空间和计划时效，变化时返回需重新预检。并发请求只有一个得到 `run_id`。 |
| `GET /api/v1/stress/current` | `current` | 返回当前或最后一次运行。包含版本、运行 ID、状态、阶段、进度、最近统计、判定依据及报告状态。 |
| `POST /api/v1/stress/skip` | `skip` | 接受 `run_id` 与 `phase_id`。重复或过期指令不会推进当前阶段两次。 |
| `POST /api/v1/stress/stop` | `stop` | 接受 `run_id`。标记结束并停止当前负载，重复指令返回同一运行状态。 |
| `GET /api/v1/stress/history` | `history` | 返回排序、分页的运行摘要。 |
| `GET /api/v1/stress/runs/{run_id}` | `run.get` | 返回指定运行各阶段和结果。 |
| `POST /api/v1/stress/runs/{run_id}/reports` | `report.export` | 根据已经持久化的运行内容生成报告，同一运行 ID 可重试。 |
| `GET /api/v1/stress/reports/{run_id}?format=html` | `report.resolve` | 支持 `html`、`txt`、`json`。Rust 在限定报告目录内打开控制器返回的文件并流式读取。 |

控制器内部使用 `IWorkload.ProbeAsync` 和 `IWorkload.RunAsync`。适配器输出 `device_ready`、`stats`、`error`、`done` 四类事件，含稳定设备 ID 和单调时间。`stats` 含有效工作量、校验次数和错误增量。`done` 报告退出原因及覆盖。`RunAsync` 接受阶段截止时间、磁盘预算和取消信号。引擎能力需要时提供负载门控。控制器独占阶段推进权。运行状态为 `starting`、`running`、`stopping`、`completed`、`interrupted`。阶段最终状态为 `passed`、`failed`、`partial`、`skipped`、`interrupted`、`unknown`。

```csharp
internal interface IWorkload
{
    ValueTask<WorkloadCapability> ProbeAsync(PhaseRequest phase, CancellationToken cancellationToken);
    Task RunAsync(PhaseExecution execution, Func<WorkloadEvent, ValueTask> emit, CancellationToken cancellationToken);
}
```

`PhaseRequest` 包含测试 ID、选定设备及后端。`WorkloadCapability` 包含可用状态、原因和实际支持的设备。`PhaseExecution` 包含阶段 ID、单调截止时间、剩余预算和组合测试需要的高低负载时序。`WorkloadEvent` 对应上述四类事件。阶段 ID 在计划中生成并保持稳定，报告可用它关联样本与事件。引擎原始输出先经过适配器验证和归一化，再由单一控制循环写入运行状态。

## 任务 1　核对辅助程序与插件能力

**文件**　`tools/stress/README.md`、`tools/manifest.json`、`tests/stress/fixtures/`。上游协议参照本地 `stresslab_native.py` 的 `EngineRun`、`NativeCpuS`、`NativeRamS`，以及 `stresslab.py` 的 `GpuGameLoad`、`GpuS`、`VramS`。

- [x] 从已对照 SourceForge 校验值的 StressLab v13.4 包确认 `stresslab-engine.exe` 和 `gpu_power_helper.exe` 的 PE 架构、SHA-256 和文件版本。记录 `memtest_vulkan` 0.5.0 的上游版本及对应哈希。将上游发布物作为隔离验证输入，项目插件清单登记组件、版本、架构、来源、许可证材料、哈希和能力。
- [ ] 在本地验证目录逐项探测。CPU 工具先用 `info` 和帮助确认拓扑和接口。对 CPU、缓存、RAM、FMA 分别截取启动、统计、错误及停止事件。GPU 工具先探测设备和各渲染器，再用手动指定的短测核对实际选卡、后端、光追、校验、异常退出和可停止性。用适配器夹具覆盖缺失事件和不支持的选项。
- [ ] 对照确认结果选择组件。优先使用对应源码构建或来源可追溯且通过协议、设备和发布验证的原版二进制。CPU／缓存／RAM／FMA 采用 `stresslab-engine.exe` 或任务 4 的独立 CPU 工具。DirectX 12／Vulkan 使用 `gpu_power_helper.exe` 或任务 5 的独立 GPU 工具。OpenGL 在任务 5 单独验证，显存按任务 5 接入 `memtest_vulkan`。
- [x] 写自动验收 `tests/stress/verify-plugins.ps1`。同一个短测适配器样例分别输入正确和损坏的组件元数据，要求报告版本一致，哈希不匹配时对应能力为不可用。组件验证结论记录到 `tools/stress/README.md`，列出每个后端的覆盖证据。

短测已验证 CPU 引擎 0.2.2 的混合负载、缓存、FMA、256 MiB 内存模式、主动停止和故障返回。GPU helper 在 UHD 730 上通过 Vulkan 短测，DirectX 12 返回 `device_lost`。独立控制器在该核显上通过 Vulkan 预检、负载启动和主动停止短测，保存 2 次校验和 0 个错误。光追、OpenGL、显存和多卡覆盖仍需分别实测。结果和指纹见 [辅助程序记录](../../../tools/stress/README.md)。

## 任务 2　控制器、队列与恢复

**文件**　`tools/stress/AdlinkStress.csproj`、`tools/stress/Program.cs`、`tools/stress/Protocol.cs`、`tools/stress/RunController.cs`、`tools/stress/RunStore.cs`、`tools/stress/Workloads/IWorkload.cs`、`tools/stress/tests/StressChecks.csproj`。

- [ ] 用模拟时钟和模拟负载写失败用例。任意顺序传入 `[gpu,cpu]`、两轮、每项 5 分钟，预检输出 `[(1,cpu),(1,gpu),(2,cpu),(2,gpu)]`，估时 20 分钟。缺少 GPU 时输出原因。接受跳过后 `gpu` 阶段仍留在计划证据中。过期计划与未知测试 ID 返回结构化错误。
- [ ] 实现配置校验和展开队列。在创建运行前取得 Windows 全局命名互斥锁。由同一专用线程持有和释放，覆盖负载停止及最终落盘。状态按用户保存。第二个会话或用户在已有运行期间收到冲突或权限错误。启动时取得互斥后才检查和恢复持久化状态。
- [ ] 实现单调时钟和取消。用阶段 ID 处理重复跳过，停止操作优先。首错且启用停止时结束整次任务并标记后续阶段未运行。正常到时请求适配器完成当前校验并回报覆盖。统计零工作量、提前退出以及没有完成事件分别测试。
- [ ] 实现追加事件和原子检查点。状态保存在 `%LOCALAPPDATA%\ADLINK Maintenance Tool\Stress`。开始、阶段转换、错误和结束立即保存，运行中按约 5 秒写检查点。上一进程退出后恢复为 `interrupted`，保留已完成和正在执行阶段的证据。用两次并发启动、过期跳过与终止控制器后的重启验证。用可释放的 Windows 电源请求保持任务运行时唤醒。
- [ ] 运行 `dotnet run --project tools/stress/tests/StressChecks.csproj -- scheduler recovery`，断言队列只前进一次、实际运行时长与测试时钟一致、任务完成后锁和唤醒请求释放。

## 任务 3　本机 Rust 路由和共用监测

**文件**　`backend/src/api/stress.rs`、`backend/src/api/mod.rs`、`backend/src/services/stress_process.rs`、`backend/src/services/mod.rs`、`backend/src/web.rs`、`backend/src/desktop.rs`、`backend/build.rs`、`tools/stress/TelemetryClient.cs`。

- [ ] 写本机路由测试，使用模拟 NDJSON 控制器。验证并发 `start`、跨来源操作、非 UUID 报告 ID、超出报告目录的路径和 Windows 组件缺失。报告流保持正确类型和下载文件名。
- [ ] 参照 `monitor_process.rs` 接入固定路径 `tools/stress/adlink-stress.exe`，复用 `is_local_request` 和进程树管理。继承的 Windows Job Object 在关闭时回收控制器和负载。路由请求中断与控制器任务结束采用独立生命周期，确保刷新页面时压力任务继续。
- [ ] 启动控制器时通过父进程传入实际本机监听地址。控制器用 `stress-<run_id>` 调用 `consumer.renew`，约 3 秒续租，读取 `/api/v1/monitor/snapshot?window=live&history=false`，结束时释放。采样调用设单独超时，控制器记录缺测及恢复。页面实时快照使用前端自己的采样租约，页面租约释放后，运行租约继续生效。
- [ ] 为报告目录注册受限的 Tauri 命令。退出时先让控制器落盘并结束负载，再结束监测采集进程；在无法正常停止时关闭本次任务的 Job Object。用 `cargo test --locked --features desktop,cli stress` 验证路由。打包冒烟覆盖切页、关闭程序、子进程树清理和报告下载。

## 任务 4　CPU、缓存、内存及 FMA

**文件**　`tools/stress/Workloads/CpuWorkload.cs`、`tools/stress/Workloads/MemoryWorkload.cs`、`tools/stress/cpu-worker/`、`tools/stress/tests/CpuChecks.cs`。原版引擎通过任务 1 后走包装层。替代路径为独立自包含 `adlink-cpu-load.exe`，生产同一组标准事件。

- [ ] 写夹具，输入 CPU 工具的 `start`、零统计、真实校验、已知错误和退出。断言零工作量、缺终态和有效失败得到各自的结果。夹具覆盖错误样本的 `worker`、期望与实际值。用原版可对照的故障注入或独立测试引擎构造已知错误。
- [ ] 实现原版 NDJSON 适配。替代路径用 .NET 的受支持指令集和确定性整数工作负载，使用独立已知答案或交叉校验，按实际 CPU 能力选择指令。FMA 用独立已知结果核对处理块，记录内核和工作量。用标准输入控制停止或传递同步负载门控。
- [ ] 缓存使用 Windows 拓扑 API 读取物理核心、处理器组和 L2／L3 共享域。按域选择工作集，分别执行并发与单核阶段。内存先读可用容量与提交余量，以物理内存约 75% 为目标并保留系统余量。执行可独立验证的多模式写读，记录锁页结果、覆盖字节、已完成模式以及写入者和验证者。覆盖不足时由控制器写出具体原因。
- [ ] 运行 `dotnet run --project tools/stress/tests/StressChecks.csproj -- cpu cache ram`。在 ADLINK 实机核对 CPU 和 RAM 用量、缓存拓扑、有效验证计数、FMA 覆盖及手动停止行为。

## 任务 5　GPU、显存与设备映射

**文件**　`tools/stress/Workloads/GpuWorkload.cs`、`tools/stress/Workloads/VramWorkload.cs`、`tools/stress/gpu-worker/`、`tools/stress/tests/GpuChecks.cs`。

- [ ] 建设备夹具。两张同型号 GPU 具有不同 LUID 或 PCI 位置，模拟一个后端的枚举顺序相反，再注入目标错误。要求启动回报的真实设备和预选设备一致。缺少可靠映射时，该后端与卡的组合显示不可用。OpenGL 只有在能验证当前上下文归属时才声明支持指定设备。
- [ ] 接入已验证的 GPU 原版 helper。若需要替代实现，`gpu-worker` 用 C++ 独立构建 Direct3D 12、Vulkan、OpenGL 后端，运行渲染或计算负载，以及定期回读的整数已知答案校验。OpenGL 可用片元着色器做整数校验。光追以设备查询和实际渲染结果判定，单独保存光追可用性和执行证据。提供连续载荷与门控载荷选项。
- [ ] 单 GPU 或全部设备运行时分别记录成功启动的设备与后端。三后端轮换按约一分钟切换，计入同一个 GPU 阶段的总时间。关闭错误校验时记录压力覆盖并明确校验状态。区分正常停止、校验错误、设备丢失和启动失败。用模拟后端测试切换时未结束的旧进程和设备移除。
- [ ] 接入 `memtest_vulkan` 日志和实际设备回报。每个确认的目标使用隔离日志文件。去重迭代，解析错误、校验量和带宽，允许统计报告间隔渐长。对错误设备、相同设备启动两次、部分日志行和进程提前退出建立固定夹具。
- [ ] 运行 `dotnet run --project tools/stress/tests/StressChecks.csproj -- gpu vram`。在集显和独显上分别核对三后端、轮换、光追选项和实际显存覆盖。在双卡设备验证切换和同时运行。

## 任务 6　磁盘、整机功耗和瞬态负载

**文件**　`tools/stress/Workloads/DiskWorkload.cs`、`tools/stress/Workloads/CombinedWorkload.cs`、`tools/stress/tests/DiskChecks.cs`、`tools/stress/tests/CombinedChecks.cs`。

- [ ] 用临时目录、小块预算与虚拟空间探测验证磁盘测试。预算剩余 900 KB，下一块 1 MiB 时停止写入。测速写入也扣减预算。中途篡改块时要求读回校验失败。用低空间、重解析点、同名已有文件和强制退出重启覆盖路径及清理行为。
- [ ] 磁盘在系统卷的应用专用目录建立每次运行独占的临时文件，使用新建语义。测速与读写验证分阶段报告。有对齐支持时使用直接或写直达 I/O，并记录实际采用的 I/O 模式。每块写入前检查空间和剩余预算，完成后更新本次运行总量并校验。清理按本次运行 ID 和记录的文件执行，避免误删其他文件。提前达到上限时保留已验证数据量和覆盖判定。
- [ ] 功耗组合启动任务 4 的 FMA 和任务 5 的 GPU 持续负载。瞬态使用同一控制时基按配置同时下发高低负载，记录开始确认、实际步长和完成周期。以 2／5 秒档和对称／非对称配置测试时序。夹具模拟一侧启动失败或运行中退出，要求正确标记失败或部分覆盖，停止时两侧都退出。
- [ ] 运行 `dotnet run --project tools/stress/tests/StressChecks.csproj -- disk combined`。在可控空间下验证系统盘流程，记录吞吐与计入预算的写入量。实际设备上对照 CPU／GPU 监测曲线确认持续负载和瞬态高低切换。

## 任务 7　事件、历史与报告

**文件**　`tools/stress/StressReport.cs`、`tools/stress/RunStore.cs`、`scripts/stress/events.ps1`、`tools/stress/tests/ReportChecks.cs`。

- [ ] 写边界夹具，事件位于阶段起点、终点以及本次任务外。使用 `[start,end)` 匹配，保留事件来源、ID 和设备匹配质量。采集权限不足、覆盖范围不足与查无事件分别展示。保留并测试需关注的纠正事件与明确故障的判定。
- [ ] 复用 `scripts/diagnostic/events.ps1` 的事件查询和字段提取方式，限定运行时间与 WHEA／显示驱动相关提供程序。阶段记录关联温度、负载、功耗和缺测。保存配置、执行覆盖、插件信息、事件证据和中断状态，按运行 ID 查询历史。
- [ ] 生成自包含 HTML、TXT、JSON。默认输出到 Windows 文档的 `ADLINK Maintenance Tool\Stress Reports`。自动导出关闭时保留手动导出入口。报告路径按运行 ID 和格式生成，采用临时文件加原子替换。测试 HTML 转义、大整数、未完成运行、重复导出和只读目录错误。用 `dotnet run --project tools/stress/tests/StressChecks.csproj -- reports` 核对三种格式的一致性。

## 任务 8　压力测试页面

**文件**　`frontend/index.html`、`frontend/src/main.ts`、`frontend/src/stress/StressPage.tsx`、`config.ts`、`api.ts`、`RunView.tsx`、`History.tsx`、`stress.css`、`config.test.ts`、`frontend/src/monitor/MonitorPage.tsx`、`LiveMetrics.tsx`。

- [ ] 为预设和配置编写 Node 测试。快速 15 分钟、标准 90 分钟、通宵 480 分钟，单改测试、时长或轮数后为自定义。前端依据预检响应展示设备与不可用原因。
- [ ] 在系统监测后加侧栏图标和页面。复用硬件概要并参数化现有曲线组件。按参考图保留四个预设、预计时长、开始按钮、测试卡、条件选项和底部历史。实现确认实际队列、GPU 选择、渲染器、磁盘写入上限及瞬态选项。
- [ ] 运行视图展示当前轮次、任务与阶段剩余时间、阶段指标、实时曲线和结果。停止及跳过提交阶段或运行 ID。离开页面停止页面轮询，返回后恢复当前任务。历史提供查看、刷新、按格式导出和打开目录。
- [ ] 在 `frontend/package.json` 的现有测试命令中纳入 `src/stress/*.test.ts`。运行 `npm.cmd --prefix frontend test` 与 `npm.cmd --prefix frontend run build -- --configLoader runner`。在桌面实测宽窄窗口、键盘操作、不可用选项、切页返回、停止和报告。

## 任务 9　便携包、MSI 和整体验收

**文件**　`installer/build-stress.ps1`、`installer/build-portable.ps1`、`installer/build-msi.ps1`、`installer/MaintenanceTool.wxs`、`tests/stress/verify-package.ps1`、`tools/stress/README.md`。

- [ ] 构建或选取经过任务 1 验证的插件，按清单核对哈希、架构和许可证材料。自包含发布控制器，把 `tools/stress`、对应脚本和许可材料放入 x64 ZIP 与 MSI。构建输出沿用工作区 `backend/target`，避免在用户目录另建大型 Cargo 缓存。ARM64 包按实际可用插件声明能力。
- [ ] 依次运行 .NET 控制器夹具、Rust 本机路由测试、前端测试和既有健康检查回归。解压便携包并断网验证插件启动与报告导出。在可用环境安装 MSI，核对插件路径及卸载清单。报告真实磁盘测试使用的空间与实际写入量。
- [ ] 在 ADLINK 集显机跑快速预设、系统盘和共享显存场景。在独显机核对三种 GPU 后端、光追和多卡，在适用环境完成整机功耗、瞬态、完整 8 小时通宵及停止／恢复验证。保留运行明细和时间范围。按实机覆盖记录未验证的架构或硬件组合。

## Windows x64 便携测试包

2026-12-10 生成便携测试包，包含桌面压力测试页、独立控制器、CPU／缓存／内存引擎和单 GPU Vulkan 辅助程序。`build-portable.ps1` 使用 `-StressController`、`-StressPluginDirectory` 和 `-StressLicenseDirectory` 显式选入两项 Windows x64 验证组件，并沿用工具清单的 SHA-256 校验。预设保留完整队列，可用性由预检返回。页面显示最近一次运行并提供 JSON 下载。

解包后通过桌面程序的本机接口确认 Intel UHD Graphics 730 可用，启动 Vulkan 负载，完成 2 次校验、0 个错误，并保存手动停止结果。界面点击流程仍需确认。显存、磁盘、整机功耗、瞬态负载、完整历史和报告仍按上面的任务验收。

第二个便携测试包新增系统盘读写校验、单 GPU 显存测试、CPU FMA 与 GPU 同时加载、运行历史，以及 HTML／TXT／JSON 报告。磁盘测试在系统卷保留 2 GiB 可用空间，在所有轮次共用一个写入预算，用写直达临时文件做分块校验。显存使用固定的 memtest_vulkan 0.5.0，目前单次最多 5 分钟。超出时长的阶段报告部分覆盖。控制器单独续租监测并按阶段记录样本。报告保存 WHEA 与显示驱动事件的读取状态，按时间对应阶段。

从最终 ZIP 解包后通过桌面程序的本机接口短测。磁盘写入并读回 3 MiB，显存工具报告 3 GB 累计校验量，整机功耗阶段从 CPU 和 GPU 同时收到校验数据。三项均手动停止且记录 0 个错误。验证了临时文件清理、历史查询和三种报告自动导出。本次事件查询范围内无匹配事件。图形界面点击、瞬态负载、多 GPU、其他图形后端、独显、长测及 MSI 验收仍待完成。

Windows GPU Engine 与 LibreHardwareMonitor 的 Intel GPU 记录按适配器 LUID 关联。系统监测和压力测试图表共用关联后的利用率，有效的 0% 读数保留。无法确认同一适配器时保留各自读数。GPU 测试可指定 Vulkan 或试验性的 DirectX 12。光追按驱动能力自动启用，实际后端和光追状态保存到阶段结果与报告。OpenGL 和轮换仍按任务 5 实现。

## 任务 10　按截图实现运行详情

- [x] 在控制器测试中覆盖旧记录、无效运行 ID、部分写入的日志和真正的零读数。使用原始引擎的协议样本对照 CPU、内存和 GPU 专属指标。
- [x] 扩展可选的阶段指标，更新 CPU、GPU 和磁盘适配器。保留显存已有的吞吐和校验字段。整机功耗保留两侧各自的指标。
- [x] 从现有阶段快照和 NDJSON 日志读取最近事件和温度、功耗、利用率曲线。按运行 ID 路由查询，防止跨运行或驱动设备数据混用。旧记录没有采样时仍能显示结果。
- [x] 在压力测试中切换配置与运行视图。复用同一个队列控制器、监测读数和图表组件，展示进度、专属指标、运行日志、以及最近 30 秒和全程趋势。结束后可查看或导出结果，历史可打开相同的视图。
- [x] 执行控制器测试、Rust 路由测试和前端构建。从 Windows x64 ZIP 解包，经本机接口验证 CPU 阶段详细指标、跳过后进入 Vulkan 阶段、手动停止、历史和趋势数据。
- [ ] 在实际桌面窗口完成点击验收，覆盖预检确认、开始后切换、停止、趋势范围以及从历史打开详情。


## 细化运行趋势和停止报告

1. 给控制器的停止请求增加延后导出选项。验证开启自动导出时，界面手动停止后仍保存运行结果，只有用户操作才下载报告。验证原有停止请求及自动结束仍可自动导出。
2. 改用压力测试专用图表。复用时间分桶和缺测分段逻辑，绘制温度色阶、功耗和利用率双轴、阶段背景与同步游标。保留已有两种时间范围及峰值摘要。
3. 控制器每秒读取监测快照，独立维持采样租约。历史继续用分桶保留峰谷。
4. 停止后显示结果与报告操作。验证关闭、HTML 快速导出、格式选择、历史重新导出及窄窗布局。

2026 年 12 月 11 日，在 Windows x64 解包目录启动程序并通过本机服务验证压力测试页面。CPU 短测确认约 1 秒采样、双图同步游标与时间范围切换。手动停止后关闭弹窗，历史中保留结果，报告目录保持空。验证 HTML 和 JSON 下载，TXT 通过报告接口验证。GPU 短测验证功耗与利用率图中的 GPU 利用率读数。前端 10 项测试及控制器回归通过。

报告导出修复后，解包验收确认停止后关闭弹窗不生成文件。从历史详情导出三种格式均写入磁盘并显示路径。停止弹窗选择 JSON 时仅写入 JSON。

## 瞬态负载与 GPU 渲染器轮换

1. 验证原生 CPU 的 `active` 命令及 OpenGL 着色器的启停、整数回读和进程清理。OpenGL 在控制器的独立工作进程中运行，通过标准输入控制负载，标准输出提交结果。
2. 瞬态阶段在两侧就绪后切换负载，核对 2/2、5/5、2/4、5/7 秒四种配置，记录高低负载状态、完成周期、双方校验计数和错误。
3. GPU 轮换以 OpenGL、DirectX 12、Vulkan 为序，每个时段最多 60 秒。预检识别不可用后端，独立记录其状态，持续执行其余可用后端。显卡设备丢失和已验证错误保留为失败，并遵循首错停止设置。
4. 报告和运行视图显示瞬态周期、实际渲染器、每个后端的执行结果和光追状态。验证首错、手动停止、缺少后端、周期切换、实机短测和便携包。

在 Intel UHD Graphics 730 上完成实机短测。非对称瞬态阶段执行两轮 2 秒加载、4 秒空闲。空闲状态观察到 CPU 吞吐为零，高负载期间 CPU 和 GPU 均完成校验，错误数为零。OpenGL 单项和 Vulkan 单项均完成回读校验。关闭首错停止后，轮换按顺序进入三种渲染器。OpenGL 完成 58 次校验，DirectX 12 完成 54 次校验后报告设备丢失，控制器保留失败结果并进入 Vulkan。预设仍默认使用 Vulkan。OpenGL 通过 Windows 为上下文选定的显卡执行，本次验收覆盖单 GPU。
