# 工控机故障诊断实施计划

> 按任务执行并勾选各步骤。执行时使用 Superpowers 的 executing-plans 或 subagent-driven-development 技能。

**目标**　交付可在工控机本地运行的只读诊断，包括系统概况、故障趋势、原始证据、历史变更和离线 ZIP 导出。

**架构**　Windows PowerShell 5.1 负责读取系统数据。Rust 和 Actix 负责分类、归并、接口及 ZIP 封包。React + TypeScript 接管现有诊断页，浏览器和 Tauri 由同一个 Actix 服务提供页面与 API。

**技术栈**　Rust、Actix、Tauri、Windows PowerShell 5.1、React、TypeScript、Vite。

**设计依据**　[已审核的故障诊断设计](../specs/2026-12-03-fault-diagnostics-design.md)。

## 全局约束

- 扫描范围为最近 7、30、90 天，默认 7 天。固定 UTC 左闭右开区间，额外读取扫描区间起点前最多 24 小时的归并证据。故障变更窗口从每组首次纳入统计的故障向前回看 7 天。7 天按本地日分桶，30 和 90 天按本地周分桶。
- 单次扫描建议限制为 System、Application 各 2,000 条匹配事件，Windows Update 和 SetupAPI 各 1,000 条安装记录，总采集时限 90 秒。超过总时限时保留已完成的来源，尚未完成的来源标明超时。到达任一上限时记录对应来源状态。用 1 条额外记录区分恰好等于条数上限与截断。
- 扫描只读，数据保存在本机。支持浏览器模式和 Tauri 桌面模式。目标机使用 MSI 内置的 WebView2 和 Windows PowerShell 5.1。Node.js 使用开发机的 24 LTS，前端依赖写入 npm 锁文件。
- 构建与打包前后测量 Windows 和 macOS 可用空间。复用 Cargo 缓存与两种架构的固定版 WebView2。测试、解包和安装校验使用有明确归属的临时目录，完成后清理。遵守项目的磁盘清理约定。 [CLAUDE.md](../../../CLAUDE.md#构建与临时文件清理)
- 执行阶段只暂存各任务列出的文件。首次提交前核对当前分支的用户改动。

## 文件与数据契约

| 文件 | 职责 |
|---|---|
| backend/src/diagnostic/mod.rs、events.rs、changes.rs | 定义共享数据模型、事件归并和计数、变更关联规则。 |
| scripts/diagnostic/overview.ps1、events.ps1、changes.ps1、dump-inventory.ps1 | 采集 CIM、Windows 事件、本地变更记录与转储清单。 |
| backend/src/api/diagnostic.rs、backend/src/diagnostic/scans.rs | 本机 HTTP 接口、采集协调和快照保留。 |
| backend/src/diagnostic/export.rs、backend/src/api/script.rs | ZIP 写入和复用现有维护锁及 NDJSON 事件格式。 |
| frontend/package.json、package-lock.json、tsconfig.json、vite.config.ts、src/diagnostic/ | 前端构建与测试、React 页面、API 类型及样式。 |
| frontend/index.html、backend/build.rs、backend/src/main.rs | 挂载诊断页、嵌入生成的 JS 与 CSS、保留现有导航。 |
| installer/build-msi.ps1、installer/MaintenanceTool.wxs、README.md、docs/API-设计文档.md | 构建入口、采集脚本交付、使用及接口说明。 |

沿用 API 响应的 success、message、data、error_code。日期为 ISO 8601，传输与比较统一使用 UTC。Windows 采集脚本使用系统本地时区计算日和周边界，按周一分周，再转成 UTC 边界交给 Rust。窗口两端的桶截断至扫描范围。测试注入边界，覆盖夏令时切换时的 23 小时和 25 小时本地日。

~~~text
Window { start_utc, end_utc }
SourceStatus { source, status, requested_window, retained_window?, detail? }
RawEvent { channel, provider, event_id, record_id, recorded_at, occurred_at?,
           boot_key?, report_id?, signature?, fields, message? }
Incident { id, category, time, time_basis, signature, evidence[] }
Finding { category, signature, first_seen, last_seen, count, incident_ids[], changes[] }
Change { kind, time, title, kb?, inf?, version?, component_id? }
DumpSummary { id, kind, modified_at, size_bytes }
ScanResponse { scan_id, days, window, sources, counts, buckets, incidents,
               findings, dumps, estimated_report_bytes }
~~~

类别枚举为 blue_screen、unexpected_shutdown、app_crash、graphics_reset、hardware_driver。来源状态为 read、empty、partial_history、denied、missing、failed、limited。进程内的 DumpSource 额外保存路径和文件元数据，用于导出校验。对外接口返回 DumpSummary。扫描快照额外保存同次采集的系统概况、转储配置与变更。

## 审查重点

- 故障停在扫描边界外，Windows 在下次启动后写入日志。按可确认的发生时间判定计数，保留对应的原始证据。任务 1。
- 多个供给方为同一故障写入日志。测试蓝屏与异常关机的归并，同时保留相同签名的多次独立故障。任务 1。
- 可读取的通道缺少完整历史，或只有一个来源读取成功。页面标注「已采集到」，区分空结果和历史不足。任务 2、5。
- 并发范围不同、扫描快照过期或转储 ID 来自另一份快照。返回可辨认的失败，并保持当前扫描记录。任务 3、4。
- 大转储、磁盘不足、读取途中出错。验证 ZIP64、失败清理以及无转储时的报告可用性。任务 4。

## 任务 1　事件分类、归并和变更关联

**文件**　新增 backend/src/diagnostic/mod.rs、events.rs、changes.rs 和相邻测试，修改 backend/src/main.rs 声明模块。合成输入放在 tests/diagnostic/fixtures/。

**接口**　events.rs 提供 analyze_events(events: Vec<RawEvent>, window: Window, bucket_boundaries: &[Window]) -> EventAnalysis。EventAnalysis 包含 counts、buckets、incidents、findings。changes.rs 提供 attach_changes(findings: &mut [Finding], incidents: &[Incident], changes: &[Change])。原始事件先按通道与记录 ID 去重，再归并成 Incident，最后从同一组 Incident 计算图表、计数和发现。

- [ ] 定义诊断模型和测试。blue_screen_merges_same_boot_evidence 断言同一次启动边界的 41、6008 与 BugCheck 计 1 次蓝屏并保留三条证据。shutdown_outside_window_is_excluded 断言起点前发生、起点后记录的关机计 0 次。shared_report_id_merges_app_records 断言 Application Error 与同报告 ID 的 WER 计 1 次，报告 ID 相异的重复故障分别计数。timing_only_update_is_a_lead 断言 59 个独立 0x141 事件保留 59 次，两天前的更新标为「时间接近」。
- [ ] 从 backend 运行 cargo test --locked diagnostic::。记录待实现行为导致的失败。
- [ ] 落实提供程序、通道和事件 ID 的联合匹配。System 采集 Kernel-Power 41、EventLog 6008、Microsoft-Windows-WER-SystemErrorReporting 1001、Display 4101、WHEA-Logger 17/18/19/20/46/47 和 Kernel-PnP 219。Application 采集 Application Error 1000、Application Hang 1002 与 Windows Error Reporting 1001。只在 WER 明确为 LiveKernelEvent 且代码为 117 或 141 时归为显示重置。WER 一般报告按 EventName 分类。关机归并使用同一次可确认的启动锚点，例如 Kernel-General 12。证据不足时保留独立记录。界面文案依据时间来源显示「发生时间」或「记录时间」。
- [ ] 实现已确认组件的精确匹配。限定相同设备标识、INF 或可核实的组件和版本线索。其他近邻变更标为「时间接近」。按类别影响、频次和最新时间稳定排序，保持原始证据可展开。
- [ ] 重跑诊断模型测试，核对每类计数等于该类分桶之和。通过后提交此任务文件。

## 任务 2　Windows 采集、系统概况和转储查询

**文件**　新增 scripts/diagnostic/ 下四个采集脚本、backend/src/api/diagnostic.rs 与 tests/diagnostic/Collectors.Tests.ps1，修改 api/mod.rs、main.rs 注册路由。

**接口**　overview.ps1 与 dump-inventory.ps1 可独立运行。events.ps1 接受 -StartUtc、-EndUtc、-MaxPerChannel、-Days，返回原始事件、各通道状态和用于显示的 bucket_boundaries。changes.ps1 接受 -StartUtc、-EndUtc、-MaxPerSource。沿用 Write-JsonOutput/Write-JsonError。GET /api/v1/diagnostic/overview 和 GET /api/v1/diagnostic/dump-type 使用现有 is_local_request 和 run_script。后一接口返回实时配置与文件概况。导出 ID 由任务 3 生成。

- [ ] 添加失效场景测试。log_retention_reports_partial 覆盖可读通道最早记录晚于查询起点，full_coverage_empty 区分完整覆盖且没有匹配记录。dump_inventory_uses_configured_path 覆盖实际配置覆盖 Windows 默认值，以及目录缺失和拒绝访问。setupapi_extracts_completed_install 仅接受带成功结束状态的安装段，并验收时间、INF 和设备标识字段。
- [ ] 用 Invoke-Pester -Path tests/diagnostic/Collectors.Tests.ps1 运行上述测试，确认预期失败。
- [ ] 采集系统概况、CrashControl 和本地转储。查询 System、Application 时在查询层按通道、日期、提供程序和事件 ID 过滤，并从事件 XML 提取结构化字段。通道缺失、日志轮转、时间上限和单个读取失败转换成来源状态。单一来源的失败保留其余结果。
- [ ] 用 Windows Update 的本地 QueryHistory 读取成功安装结果。按段解析 SetupAPI.dev.log，以 Windows 本地时区转换时间，保留成功安装记录。采集区间从扫描起点额外回看 7 天，Rust 再按具体故障窗口过滤。
- [ ] 用 Windows PowerShell 5.1 运行 Pester。普通用户用真实 CIM 和日志试跑 GET 两个接口，核对响应格式、时间、容量和采集状态。执行通过后提交此任务文件。

## 任务 3　扫描协调和快照

**文件**　新增 backend/src/diagnostic/scans.rs，修改 api/diagnostic.rs、main.rs，锁定新增依赖。测试放在 scans.rs 与 API 模块相邻位置。

**接口**　ScanStore 由 start_server 在 HttpServer 工厂外创建，作为共享 app_data。POST /api/v1/diagnostic/scan 接受 { "days": 7 }，有效值为 7、30、90。ScanStore::get(&self, scan_id: &str) -> Option<Arc<ScanSnapshot>> 提供按标识读取。ScanSnapshot 包含 ScanResponse、系统概况、变更、转储配置和服务器端的 DumpSource 映射。

- [ ] 写并发和生命周期测试。same_range_shares_one_collection 断言并发 7 天请求共用一次采集且 scan_id 相同。different_range_conflicts 断言并发 90 天请求为 409。expired_or_evicted_snapshot_is_unavailable 用可控时钟验证 30 分钟到期、最近三份保留和第四份逐出。failed_scan_releases_inflight 断言失败后同范围可重试。
- [ ] 从 backend 运行 cargo test --locked diagnostic::。确认新增断言覆盖尚未实现的行为。
- [ ] 生成随机 scan_id 和绑定快照的 dump_ids。在请求起始固定 UTC 窗口，用任务 2 采集并调用任务 1 的分析函数。用共享在途任务向同范围订阅者返回同一结果。各脚本独立执行，整体截止时收集已完成项并停止剩余读取。处理任务失败、等待端断开和释放在途状态。来源全部失败时返回明确的错误，部分成功时回传来源状态和已采集结果。
- [ ] 运行 Rust 诊断测试并向本机接口提交 7、30、90 及无效 days，确认窗口、校验与错误结构。通过后提交此任务文件。

## 任务 4　ZIP 导出与实时进度

**文件**　新增 backend/src/diagnostic/export.rs，修改 api/diagnostic.rs、api/script.rs、Cargo.toml 和 Cargo.lock。选择单一 Rust ZIP 库，固定锁文件，采用流式写入和 ZIP64。

**接口**　POST /api/v1/diagnostic/export 接受 scan_id、output_path 和可选 dump_ids。export_snapshot(snapshot: &ScanSnapshot, output_dir: &Path, dump_ids: &[String], emit: impl FnMut(String)) -> Result<ExportResult, ExportError>。ExportResult 返回 path、size_bytes 和 items。NDJSON 沿用 type=log 和 type=result。接口复用本机请求检查和维护锁，阻塞文件操作交给阻塞任务。

- [ ] 添加 validates_snapshot_and_dump_ids、optional_dump_requires_selection、report_escapes_event_text、insufficient_space_leaves_no_partial_file 和 failed_archive_can_retry。另测转储打开失败时继续生成报告且列出原因，读途中出错时不发布不完整的 ZIP 并允许重试。用注入的文件操作或小型测试样本验证空间错误、故障清理和 ZIP64 设置。
- [ ] 从 backend 运行 cargo test --locked diagnostic::。确认导出测试的预期失败。
- [ ] 匹配当前快照内的转储 ID。精确校验目标目录是已有 Windows 本地目录，解析实际路径，拒绝设备路径、链接绕出和其他快照的 ID。校验转储存在性及扫描时保存的元数据。临时文件使用独占创建，成功完成后在同一目录以唯一名称发布。流式写入选中的转储，并按原始大小和报告预留空间。日志逐项反馈采集、跳过和完成。
- [ ] 输出 report.html、machine.json、events.json、changes.json。报告内联样式和图表，转义事件与变更内容，呈现同一快照的范围、计数、来源状态和变更。用通用的 NDJSON 任务响应复用现有事件格式及断连处理。
- [ ] 运行导出测试，用本机临时目录验证实际 ZIP 内容、离线打开、同一快照重复导出和配置中的手动勾选行为。通过后提交此任务文件。

## 任务 5　在现有导航中交付 React 诊断页

**文件**　新增 frontend/package.json、package-lock.json、tsconfig.json、vite.config.ts、src/diagnostic/{main.tsx,DiagnosticPage.tsx,api.ts,types.ts,diagnostic.css} 及页面测试。修改 frontend/index.html、backend/build.rs、backend/src/main.rs 和 .gitignore。

**接口**　现有「故障诊断」导航激活时挂载 React 页面，首次挂载读取概况与转储配置。安装包与开发模式使用 /assets/diagnostic.js、/assets/diagnostic.css 两个固定资源 URL。React 客户端通过相对路径访问 API，并使用现有选择目录能力和 NDJSON 解码约定。

- [ ] 添加页面测试。scan_range_applies_only_on_scan 断言改选择后现有计数保留，点击扫描后请求相应范围。filter_keeps_totals_and_export_scope 断言类别和时间段仅过滤详情，导出保留 scan_id。partial_sources_show_observed_counts 断言部分覆盖区别于零事件。failed_rescan_keeps_previous_snapshot 断言失败时保留上次结果和采集时间。new_scan_clears_dump_selection 断言重新扫描清除此前勾选，默认提交时 dump_ids 为空。
- [ ] 首次设置 package.json 时生成 package-lock.json，随后用 npm ci 验证可重复安装。运行 npm test，确认新增页面断言的预期失败。
- [ ] 渲染概况、五类计数、趋势及其表格、可展开证据、故障前变更和导出对话框。使用原生按钮与 details 提供键盘交互。导出显示预计大小、明确勾选项、进度和最终保存位置。用文本节点渲染原始事件。现有驱动、补丁与电源的建议入口复用当前导航。
- [ ] 让 Vite 构建单一 JS 与 CSS，不生成 sourcemap。生成 frontend/dist/diagnostic.js 和 frontend/dist/diagnostic.css。Rust 构建脚本监视两个产物，缺失时提示前端构建命令，Actix 从编译内嵌字节提供相应 MIME 类型。frontend/dist 和 frontend/node_modules 加入 .gitignore。
- [ ] 执行 npm test、npm run build，再从 backend 运行 cargo test --locked --features desktop。测试嵌入资源的 MIME 类型和内容。在 Tauri 和浏览器各用 59 次 0x141 样本核对筛选、原始记录和导出。通过后提交此任务文件。

## 任务 6　双架构打包与现场验收

**文件**　installer/build-msi.ps1、installer/MaintenanceTool.wxs、README.md、docs/API-设计文档.md。

- [ ] 打包脚本进入 frontend 后运行一次 npm ci 与 npm run build，随后进行两种架构的 Cargo 编译。使用 -Offline 时传入 npm ci --offline 并沿用 Cargo 的 --offline，依赖缓存缺失时提示需要预先准备的内容。WiX 将四个采集脚本随 MSI 安装。更新诊断 API、开发启动命令及使用说明。确认产物路径可按两种架构追溯。
- [ ] 在已有固定版 WebView2 和 WiX 的环境运行 .\installer\build-msi.ps1 -Wix <WiX路径> -WebView2Root <运行时目录>。执行 Windows 11 ARM64 上两种 MSI 的安装、启动、扫描、导出与卸载验证，确认 Tauri 加载随包 WebView2。x64 模拟运行在记录中注明。
- [ ] 保存验收版本、Windows 内部版本、架构和证据。原生 Windows 11 x64 IMB-C47 验证硬件信息、日志、可离线打开的 ZIP。Windows 10 22H2 x64 验证等效流程。缺少实机时按系统和架构列出对应待验项。
- [ ] 复核两种 MSI 的 SHA-256、安装结果及临时目录占用。提交打包与文档改动。
