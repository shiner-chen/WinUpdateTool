import { useEffect, useRef, useState } from 'react';
import { errorMessage, sendJson } from '../shared.ts';
import type { TimeWindow } from './chart.ts';

export type ReadingStatus = 'warming_up' | 'read' | 'unavailable' | 'denied' | 'timeout' | 'standby' | 'stale' | 'failed';
export type Reading = {
    metric_id: string; device_id: string; value: number | null; unit: string;
    source: string; sampled_at_ms: number | null; status: ReadingStatus;
};
export type Device = { id: string; kind: string; name: string; system?: boolean; logical_cores?: number; physical_cores?: number };
export type CaptureState = 'idle' | 'running' | 'writing' | 'complete' | 'stopped' | 'interrupted' | 'export_failed';
export type Capture = {
    state: CaptureState; id: string | null; started_at_ms: number | null; deadline_at_ms: number | null; ended_at_ms: number | null;
    duration_ms: number; elapsed_ms: number; remaining_ms: number; sample_count: number;
    valid_sample_count: number; error: string | null; formats: string[];
};
export type FpsState = {
    enabled: boolean; available: boolean; mode: 'foreground' | 'manual'; target_pid: number | null;
    target_name: string | null; status: string; error: string | null; sampled_at_ms: number | null; fps?: number | null; low_1pct?: number | null;
    low_0_1pct?: number | null; animation_error_ms?: number | null; gpu_busy_ms?: number | null;
    display_latency_ms?: number | null; generated_frames?: number | null; swap_chain: string | null;
};
export type Resources = {
    sampled_at_ms: number; warming_up: boolean; cpu_pct: number | null;
    memory: { used_bytes: number; total_bytes: number } | null; disk_pct: number | null;
    system_volume: { name: string; free_bytes: number; total_bytes: number } | null;
    network: { receive_bps: number; send_bps: number } | null;
};
export type Telemetry = {
    sequence: number; sampled_at_ms: number | null; window: TimeWindow;
    readings: Reading[]; series: { metric_id: string; device_id: string; samples: Reading[] }[]; devices: Device[];
    capture?: Capture; fps?: FpsState; resources?: Resources | null;
    cpu_threads?: number;
    network_adapters?: { id: string; name: string; link_speed_bps?: number | null }[];
    summary?: { model?: string; windows?: string; cpu?: string; memory_bytes?: number;
        network_adapters?: { id: string; name: string; link_speed_bps?: number | null }[] };
};
export type ViewWindow = 'live' | 'capture';
export const liveWindowMs = 120_000;
export const readingStatus: Record<ReadingStatus, string> = {
    warming_up: '等待首个有效样本', read: '已读取', unavailable: '传感器不可用', denied: '权限不足',
    timeout: '读取超时', standby: '设备处于待机', stale: '读数已过期', failed: '读取失败',
};

export function monitorCommand<T>(action: string, args: object = {}) {
    return sendJson<T>('monitor/commands', 'POST', { action, args });
}

export function readingFor(snapshot: Telemetry | undefined, metric: string, device?: string) {
    if (!device) return undefined;
    return snapshot?.readings.find(reading => reading.metric_id === metric && reading.device_id === device);
}

export function formatReading(value: number | null | undefined, unit = '') {
    if (value == null || !Number.isFinite(value)) return '—';
    return value.toLocaleString('zh-CN', { maximumFractionDigits: unit === 'V' ? 3 : 1 }) + (unit === '%' || !unit ? unit : ' ' + unit);
}

export function sampleTime(time: number | null | undefined) {
    return time && time > 0 ? new Date(time).toLocaleTimeString('zh-CN', { hour12: false }) : '';
}

export function readingForDisplay(reading: Reading | undefined, now: number | null | undefined): Reading | undefined {
    if (reading?.status === 'read' && reading.sampled_at_ms != null && now != null && now - reading.sampled_at_ms > (reading.metric_id === 'disk_temperature' ? 75_000 : 6500)) {
        return { ...reading, status: 'stale' };
    }
    return reading;
}

export function usePageVisible() {
    const [visible, setVisible] = useState(!document.hidden);
    useEffect(() => {
        const change = () => setVisible(!document.hidden);
        document.addEventListener('visibilitychange', change);
        return () => document.removeEventListener('visibilitychange', change);
    }, []);
    return visible;
}

export function useTelemetry(active: boolean, paused: boolean, view: ViewWindow, consumer: 'page' | 'overlay' | 'stress') {
    const [snapshot, setSnapshot] = useState<Telemetry>();
    const [views, setViews] = useState<Partial<Record<ViewWindow, Telemetry>>>({});
    const [error, setError] = useState('');
    const [loaded, setLoaded] = useState(false);
    const [revision, setRevision] = useState(0);
    const refresh = useRef<{ sequence: number; deadline: number } | undefined>(undefined);
    const lease = useRef<Promise<void> | undefined>(undefined);
    const chartWindow = useRef<ViewWindow | undefined>(undefined);

    useEffect(() => {
        if (!active || paused) return;
        const consumer_id = consumer + '-' + crypto.randomUUID();
        let pending: Promise<void> | undefined;
        const renew = () => {
            if (pending) return;
            pending = monitorCommand('consumer.renew', { consumer_id }).then(() => {}).catch(() => {})
                .finally(() => { pending = undefined; });
            lease.current = pending;
        };
        const release = () => {
            const body = JSON.stringify({ action: 'consumer.release', args: { consumer_id } });
            void fetch('/api/v1/monitor/commands', {
                method: 'POST', headers: { 'Content-Type': 'application/json' }, body, keepalive: true,
            }).catch(() => {});
        };
        renew();
        const timer = window.setInterval(renew, 3000);
        window.addEventListener('pagehide', release);
        return () => {
            window.clearInterval(timer);
            window.removeEventListener('pagehide', release);
            lease.current = undefined;
            if (pending) void pending.then(release);
            else release();
        };
    }, [active, paused, consumer]);

    useEffect(() => {
        if (!active) return;
        let stopped = false;
        let timer = 0;
        let currentRequest: AbortController | undefined;
        const poll = async () => {
            const updateChart = !paused || !!refresh.current || chartWindow.current !== view;
            const requestedView = updateChart ? view : 'live';
            const params = new URLSearchParams({ window: requestedView });
            if (consumer === 'overlay' || !updateChart) params.set('history', 'false');
            const controller = new AbortController();
            currentRequest = controller;
            const timeout = window.setTimeout(() => controller.abort('监测服务响应超时。'), 8000);
            try {
                const response = await fetch('/api/v1/monitor/snapshot?' + params, { cache: 'no-store', signal: controller.signal });
                if (response.status === 404) throw new Error('此版本未提供实时采集服务。');
                const result = await response.json();
                if (!response.ok || !result.success || !Array.isArray(result.data?.readings)
                    || !Array.isArray(result.data?.series) || !Array.isArray(result.data?.devices)) {
                    throw new Error(result.message || '无法读取实时监测数据。');
                }
                if (stopped) return;
                const next = result.data as Telemetry;
                setSnapshot(next);
                const manual = refresh.current;
                const updated = !manual || next.sequence !== manual.sequence || Date.now() >= manual.deadline;
                if (updateChart && updated) {
                    chartWindow.current = requestedView;
                    setViews(previous => ({ ...previous, [requestedView]: next }));
                    refresh.current = undefined;
                }
                setError('');
            } catch (failure) {
                if (!stopped) setError(errorMessage(failure));
            } finally {
                window.clearTimeout(timeout);
                if (!stopped) {
                    setLoaded(true);
                    timer = window.setTimeout(poll, refresh.current ? 300 : consumer === 'overlay' ? 500 : paused ? 2000 : 1000);
                }
            }
        };
        void Promise.resolve(lease.current).then(() => { if (!stopped) void poll(); });
        return () => {
            stopped = true;
            currentRequest?.abort();
            window.clearTimeout(timer);
        };
    }, [active, paused, view, consumer, revision]);

    return { snapshot, chartSnapshot: views[view], error, loaded,
        reload: () => setRevision(value => value + 1),
        refresh: () => {
            refresh.current = { sequence: snapshot?.sequence ?? -1, deadline: Date.now() + 2500 };
            setRevision(value => value + 1);
        } };
}
