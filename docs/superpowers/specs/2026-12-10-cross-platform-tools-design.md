# 跨平台工具管理

`tools/manifest.json` 登记第三方工具、能力、产物版本、来源、许可证和 SHA-256。自研采集器和控制器由各自项目构建。今后新增 Linux 后端时，继续使用稳定的工具 ID，按实际目标添加 `linux-x64`、`linux-arm64` 或 `linux-musl-*` 产物。新增工具使用 `tools/<工具>/<目标平台>/`，存量组件沿用现有调用路径。

## 清单和打包

每个产物的 `rid` 表示二进制平台，`package_targets` 显式列出可打包的应用平台。例如现有 `win-x86` smartctl 按已知兼容范围分发给 `win-x64` 和 `win-arm64`。未声明兼容的平台使用自己的产物，Linux glibc 和 musl 各自登记。`files` 列出需要随包复制的相对路径及指纹，包括程序、运行依赖和许可证材料。`input` 表示可由构建入口提供的文件，其他文件从仓库 `tools/` 下读取。

便携包和 MSI 传入明确的目标架构，使用共用脚本生成暂存目录和包内 `tools/manifest.json`。`required` 产物随目标包发布。`optional` 产物在构建入口显式提供对应组件时打包。`validation` 产物仅供开发校验。文件缺失、指纹不符或同一组件有多个适用于该平台的产物时，打包失败。包内清单记录实际分发的文件。

| 工具 | Windows x64 | Windows ARM64 | Linux |
| --- | --- | --- | --- |
| smartctl 7.5 | 随包，x86 兼容产物 | 随包，x86 兼容产物 | 待登记各平台产物 |
| PresentMon 2.3.1 | 构建时可选 | 该版本暂无对应产物 | 后续由 Linux 帧率适配器提供 |
| StressLab CPU／GPU、memtest_vulkan | 验证样本，交付随压力测试集成 | 待登记 | 待登记适用后端 |

自研 `adlink-sensors.exe` 按目标独立选择，暂存前读取 PE 头验证架构。可选 PawnIO 驱动安装器只随包含 x64 采集器且提供该安装器的包分发。Linux 后端将把 SMART、温度、压力测试等数据转换成现有能力接口，前端据此显示可用、缺组件、权限不足和不支持等状态。
