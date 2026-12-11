# 跨平台工具管理实施计划

对应 [跨平台工具管理设计](../specs/2026-12-10-cross-platform-tools-design.md)。

- [x] 统一现有工具元数据到 `tools/manifest.json`，保留验证程序指纹和 Windows 兼容目标。
- [x] 对共用暂存脚本编写回归用例，覆盖默认 x64、带可选组件 x64、ARM64 和 Linux 样例，检查错误指纹及包内清单。
- [x] 将 `build-portable.ps1` 和 `build-msi.ps1` 接入同一暂存脚本。MSI 每个目标有独立工具暂存目录。
- [x] 重新验证压力组件指纹、解包检查便携 ZIP、核对 MSI 工具文件绑定并更新压力测试计划引用。

已验证默认和可选组件两种 x64 ZIP、x64 与 ARM64 的 MSI 工具暂存和 WiX 文件绑定，以及 Linux 样例的平台筛选。实际 MSI 构建需要 WiX 和对应架构的固定 WebView2 运行时。
