import type { ApiResponse } from '../shared.ts';
import type { GpuRenderer, StressConfig, TestId } from './config.ts';
import type { Reading } from '../monitor/telemetry.ts';

export type Capability = { available: boolean; reason?: string; device_name?: string; device_id?: string };
export type Phase = { phase_id: string; cycle: number; test: TestId };
export type PlanPhase = Phase & { capability: Capability };
export type StressPlan = { plan_id: string; phases: PlanPhase[]; unavailable: PlanPhase[] };
export type GpuGraphics = { renderer: GpuRenderer; ray_tracing: boolean | null; ray_tracing_note?: string | null };
export type RendererResult = {
    renderer: GpuRenderer; state: 'passed' | 'partial' | 'failed' | 'skipped' | 'running';
    verified: number; errors: number; reason?: string | null;
};
export type PhaseMetrics = {
    workers?: number; kernel?: string; instruction_set?: string; rate?: number; work?: number;
    allocated_bytes?: number; passes?: number; pattern?: string; pattern_index?: number; pattern_count?: number;
    memory_stage?: string; stored_errors?: number; read_errors?: number; frames_per_second?: number; frames?: number;
    render_layers?: number; resolution?: string; compute_mode?: string; cpu_checks?: number; gpu_checks?: number;
    transient_state?: 'active' | 'idle'; transient_cycles?: number;
    transient_on_seconds?: number; transient_off_seconds?: number;
};
export type RunSeries = {
    metric_id: string; device_id: string; samples: Omit<Reading, 'device_id' | 'metric_id'>[];
    peak: number | null; average: number | null;
};
export type RunDetails = {
    run_id: string; bucket_ms: number; series: RunSeries[];
    events: { phase_id: string; at: string; evidence: { type: string; message?: string | null; gpu_graphics?: GpuGraphics | null } }[];
};
export type RunPhase = Phase & { metrics?: PhaseMetrics | null; device_name?: string | null; started_at?: string | null; finished_at?: string | null; gpu_graphics?: GpuGraphics | null; gpu_renderers?: RendererResult[] | null; state: string; reason?: string; verified: number; errors: number; elapsed_seconds: number;
    bytes_written?: number; bytes_verified?: number; write_bytes_per_second?: number; read_bytes_per_second?: number };
export type StressRun = {
    run_id: string; state: string; configuration: StressConfig; estimated_seconds: number;
    phases: RunPhase[]; current_phase_id: string | null; started_at: string; finished_at: string | null;
    elapsed_seconds: number; reason?: string; report_error?: string; report_export_deferred?: boolean;
};

export async function stressRequest<T>(action: string, args?: object, signal?: AbortSignal): Promise<T> {
    const response = await fetch(`/api/v1/stress/${action}`, {
        signal, cache: 'no-store',
        ...(args && { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(args) }),
    });
    const result = await response.json() as ApiResponse<T>;
    if (!response.ok || !result.success) throw new Error(result.message || `HTTP ${response.status}`);
    return result.data;
}
