export const tests = ['cpu', 'cache', 'ram', 'gpu', 'vram', 'disk', 'power', 'transient'] as const;
export type TestId = typeof tests[number];
export type Preset = 'quick' | 'standard' | 'overnight';
export const gpuRenderers = ['rotate', 'opengl', 'dx12', 'vulkan'] as const;
export type GpuRenderer = Exclude<typeof gpuRenderers[number], 'rotate'>;
export type TransientConfig = { period_s: 2 | 5; duty: 'symmetric' | 'asymmetric' };
export const defaultTransient: TransientConfig = { period_s: 2, duty: 'symmetric' };
export type StressConfig = {
    tests: TestId[];
    duration_min: 5 | 15 | 60;
    cycles: number;
    stop_on_fail: boolean;
    auto_export: boolean;
    disk_cap_bytes: '200000000000' | '500000000000' | '1000000000000';
    gpu: { target: string; renderer: typeof gpuRenderers[number]; ray_tracing: boolean; error_check: boolean; max_thermal: boolean };
    transient?: TransientConfig;
};

export const presets = ['quick', 'standard', 'overnight'] as const;
const queues: Record<Preset, TestId[]> = {
    quick: ['cpu', 'ram', 'gpu'],
    standard: ['cpu', 'ram', 'gpu', 'vram', 'disk', 'power'],
    overnight: [...tests],
};
const duration: Record<Preset, StressConfig['duration_min']> = { quick: 5, standard: 15, overnight: 60 };

export function presetConfig(preset: Preset): StressConfig {
    return {
        tests: [...queues[preset]], duration_min: duration[preset], cycles: 1, stop_on_fail: true, auto_export: true, disk_cap_bytes: '200000000000',
        gpu: { target: 'all', renderer: 'vulkan', ray_tracing: false, error_check: true, max_thermal: true },
        transient: { ...defaultTransient },
    };
}

export function estimateMinutes(config: StressConfig) {
    return config.tests.length * config.duration_min * config.cycles;
}

export function presetFor(config: StressConfig) {
    return presets.find(preset => config.cycles === 1 && config.duration_min === duration[preset] &&
        config.tests.length === queues[preset].length && queues[preset].every(test => config.tests.includes(test))) ?? 'custom';
}
