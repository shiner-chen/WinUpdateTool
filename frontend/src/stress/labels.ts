import type { StressConfig, TestId } from './config.ts';
import type { GpuGraphics } from './api.ts';

export const workloads: Record<TestId, [string, string]> = {
    cpu: ['CPU', '混合整数负载与结果校验'], cache: ['缓存', '缓存负载与读写校验'],
    ram: ['内存', '多种内存模式的写入与读回校验'], gpu: ['GPU', '图形负载与结果校验'],
    vram: ['显存', '显存写入和读回校验'], disk: ['磁盘', '系统盘写入与读回校验'],
    power: ['整机功耗', 'CPU 与 GPU 同时持续加载'], transient: ['瞬态负载', 'CPU 与 GPU 同步切换负载'],
};
export const states: Record<string, string> = {
    starting: '正在启动', running: '运行中', stopping: '正在停止', queued: '等待执行', passed: '通过',
    partial: '部分覆盖', failed: '失败', skipped: '已跳过', interrupted: '已中断', unknown: '无法判定', completed: '已结束',
};
const reasons: Record<string, string> = {
    gpu_helper_missing: '缺少 GPU 测试组件', engine_missing: '缺少 CPU 测试组件',
    gpu_no_compatible_device: '未检测到兼容的 GPU', gpu_multiple_devices_unverified: '当前版本仅支持单 GPU',
    gpu_probe_failed: '无法读取 GPU 设备', gpu_probe_timeout: '读取 GPU 设备超时',
    gpu_opengl_platform_unavailable: '当前平台无法运行 OpenGL 测试',
    gpu_opengl_target_unavailable: 'OpenGL 只支持驱动选择的默认显卡',
    gpu_opengl_unavailable: '无法初始化可校验的 OpenGL 渲染负载',
    gpu_opengl_probe_timeout: '检测 OpenGL 支持超时',
    gpu_opengl_device_mismatch: 'OpenGL 和其他渲染器使用了不同的显卡',
    gpu_renderers_unavailable: '没有可用的 GPU 渲染器',
    gpu_renderer_incomplete: '未完成此渲染器的校验',
    gpu_renderer_partial_coverage: '部分渲染器未完成校验',
    workload_unavailable: '暂未提供此项测试', not_implemented: '暂未提供此项测试',
    cpu_fma_unavailable: 'CPU 不支持 FMA 指令', power_partial_coverage: 'CPU 或 GPU 未覆盖整个时段',
    vram_helper_missing: '缺少显存测试组件', vram_wrong_device: '显存工具选择了不同的 GPU',
    vram_engine_duration_limit: '当前显存工具每次最多运行 5 分钟',
    disk_low_space: '系统卷剩余空间不足', disk_write_cap: '达到本次累计写入上限', disk_path_unavailable: '测试目录不可用',
    stopped: '手动停止', first_failure: '检测到错误后停止', user_skip: '手动跳过',
    not_run: '本次未执行', no_verified_work: '未获得有效校验数据', complete: '队列已执行完毕',
};
export const describe = (reason: string | undefined) => reason ? reasons[reason] ?? reason : '';

export const rendererNames: Record<StressConfig['gpu']['renderer'], string> = {
    rotate: '轮换渲染器', opengl: 'OpenGL', dx12: 'DirectX 12', vulkan: 'Vulkan',
};

export function graphicsSummary(graphics: GpuGraphics) {
    if (graphics.renderer === 'opengl') return 'OpenGL · 光线追踪不适用';
    const rayTracing = graphics.ray_tracing === null ? '光线追踪状态未知'
        : graphics.ray_tracing ? '光线追踪已启用' : '光线追踪未启用';
    return `${rendererNames[graphics.renderer] ?? graphics.renderer} · ${rayTracing}${graphics.ray_tracing_note ? `（${graphics.ray_tracing_note}）` : ''}`;
}
