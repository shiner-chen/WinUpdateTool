import { useEffect, useRef, useState } from 'react';
import { errorMessage, queryStatus } from '../shared.ts';
import { liveWindowMs } from './telemetry.ts';
import type { Reading, Resources, Telemetry } from './telemetry.ts';

function resourceReadings(sample: Resources): Reading[] {
    const { cpu_pct, disk_pct, memory, network, sampled_at_ms, warming_up } = sample;
    const memoryPercent = memory?.total_bytes ? 100 * memory.used_bytes / memory.total_bytes : null;
    return [
        measure('cpu_usage', 'cpu', cpu_pct, '%', 'windows_pdh'),
        measure('memory_usage', 'system', memoryPercent, '%', 'windows_memory'),
        measure('disk_usage', 'system', disk_pct, '%', 'windows_pdh'),
        measure('network_receive', 'system', network?.receive_bps, 'B/s', 'windows_ip_helper'),
        measure('network_send', 'system', network?.send_bps, 'B/s', 'windows_ip_helper'),
    ];

    function measure(metric_id: string, device_id: string, value: number | null | undefined, unit: string, source: string): Reading {
        return { metric_id, device_id, value: value ?? null, unit, source, sampled_at_ms,
            status: value != null ? 'read' : warming_up ? 'warming_up' : 'unavailable' };
    }
}

export function useLegacyResources(active: boolean, paused: boolean, refresh: number) {
    const [snapshot, setSnapshot] = useState<Telemetry>();
    const [error, setError] = useState('');
    const lastRefresh = useRef(refresh);
    useEffect(() => {
        const manual = lastRefresh.current !== refresh;
        lastRefresh.current = refresh;
        if (!active || (paused && !manual)) return;
        let stopped = false;
        let timer: number | undefined;
        let retryBaseline = manual && paused;
        const poll = async () => {
            try {
                const { data } = await queryStatus<Resources>('system/performance');
                if (stopped) return;
                const end = data.sampled_at_ms;
                const start = end - liveWindowMs;
                const readings = resourceReadings(data);
                setSnapshot(previous => ({
                    sequence: end, sampled_at_ms: end, window: { start_ms: start, end_ms: end }, resources: data,
                    devices: [{ id: 'cpu', kind: 'cpu', name: 'CPU' }], readings,
                    series: readings.map(reading => {
                        const samples = previous?.series.find(series => series.metric_id === reading.metric_id)?.samples ?? [];
                        return { metric_id: reading.metric_id, device_id: reading.device_id,
                            samples: [...samples.filter(sample => sample.sampled_at_ms != null && sample.sampled_at_ms >= start && sample.sampled_at_ms < end), reading] };
                    }),
                }));
                setError('');
            } catch (failure) {
                if (!stopped) setError(errorMessage(failure));
            } finally {
                if (!stopped && (!paused || retryBaseline)) timer = window.setTimeout(poll, 2000);
                retryBaseline = false;
            }
        };
        void poll();
        return () => { stopped = true; window.clearTimeout(timer); };
    }, [active, paused, refresh]);
    return active ? { snapshot, error } : { snapshot: undefined, error: '' };
}
