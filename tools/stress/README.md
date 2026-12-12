# 压力测试辅助程序

使用 .NET 10 SDK 从仓库根目录构建 x64 单文件控制器。`-OutputDirectory` 可指定输出目录，默认生成 `backend/target/stress-win-x64/adlink-stress.exe`。`installer/build-release.ps1` 会在同时生成 Portable 和 MSI 时自动执行此步骤。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\installer\build-stress.ps1
```

仓库提供从 StressLab v13.4 发布包提取的三个固定 x64 文件及其许可证。原始版本、文件路径和 SHA-256 见 [工具清单](../manifest.json)。辅助程序的短测日志在 `tests/stress/fixtures/`。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\stress\verify-plugins.ps1
```

| 组件 | 已验证 | 接入事项 |
| --- | --- | --- |
| CPU 引擎 0.2.2 | 单线程混合负载、缓存、AVX2 FMA、256 MiB 的十二模式内存短测。标准输入 `stop` 返回正常终态，测试故障注入产生详细错值和失败计数。 | 优先接入。内存执行记录显示 `locked: false`。32 MiB 试跑报告分配不足。手动停止时，原始引擎可同时返回 `result: pass`，应以 `reason: stopped` 区分运行状态。 |
| GPU helper，Vulkan | UHD 730 上按设备 0 启动，完成 32 帧、2 次校验、0 个错误。 | 独立控制器调用 UHD 730 上的 Vulkan 负载，预检通过，记录 2 次校验和 0 个错误，主动停止后保存 `stopped`。多卡身份和真实光追仍需设备验证。 |
| GPU helper，DirectX 12 | UHD 730 上成功通过 LUID 选择设备，短测中返回 `device_lost`，进程退出码为 3。 | 归档为设备丢失用例。当前驱动和机器组合尚未通过 DirectX 12 负载验收。实机复核时同时查显示驱动事件。 |
| OpenGL | 在 StressLab 的 Python 包装层中实现。 | 压力测试计划包含独立适配及验证。 |
| memtest_vulkan 0.5.0 | 已核对原包指纹和 x64 PE。 | 显存覆盖和多卡选卡留在显存适配任务实测。 |

GPU helper 的 `--help` 在此版本会进入默认负载。用 `--list` 查询设备，并给每次试跑设置明确的 `--duration` 和外层退出期限。原版包装层、源码核对和替代实现路径见压力测试设计与实施计划。

OpenGL 由同一个控制器可执行文件的独立子进程承担，使用系统 WGL 和显卡驱动。GPU 模式运行离屏光线步进和混合叠绘，并回读整数着色器的校验结果。瞬态模式采用固定叠绘强度，CPU 和 GPU 收到同一轮高低负载切换指令。当前 OpenGL 使用系统分配给上下文的显卡，参与轮换前核对 Vulkan 设备名称。
