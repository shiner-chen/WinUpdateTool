# 可选的 PresentMon 帧率采集

系统监测使用 Intel PresentMon 2.3.1 x64 控制台版本。上游文件名、固定下载地址与 SHA-256 见 [`tools/manifest.json`](../manifest.json)，MIT 许可见 `LICENSE.txt`。发布包分发可执行文件时需随附该许可证。仓库的 `tools/presentmon/PresentMon.exe` 保存该固定版本，一键 x64 构建会将它和许可证一起打包。当前固定资产仅提供 x64。

启动系统监测后可选择跟踪前台程序或指定 PID。Windows ETW 权限由当前账户决定。采集器使用随机且独立的会话名，关闭时按该会话名清理。采集参数已经通过该版本 `--help` 验证。

```text
--process_id <pid> --output_stdout --no_console_stats --qpc_time --v2_metrics --no_track_input --track_frame_type --session_name <name> --terminate_on_proc_exit
```

```text
--terminate_existing_session --session_name <name>
```

FPS 根据 `DisplayedTime` 计算，为有效间隔数乘以 1,000 后除以间隔总毫秒数。界面使用最近 10 秒并选取有效显示间隔最多的交换链。1% low 与 0.1% low 使用最慢的 1% 与 0.1% 间隔，分别至少需要 100 与 1,000 个间隔。录制报告对每个进程实例及交换链应用相同公式。进程名、PID、进程启动时间和交换链别名可在逐帧 CSV 中区分数据来源。

`DisplayedTime` 为 `NA` 时，原帧仍保留在逐帧 CSV。`AnimationError`、`GPUBusy`、`DisplayLatency` 和 `FrameType` 随上游可用数据填充。FPS 包括已显示的生成帧，`FrameType` 也用于统计生成帧。逐帧 CSV 记录 `CPUStartQPC` 及其对应的 Unix 时间（毫秒）。
