import { useEffect, useMemo, useRef, useState } from 'react';
import { bucketExtrema, nearestPoint, splitSegments } from '../monitor/chart.ts';
import type { Point } from '../monitor/chart.ts';
import { formatReading } from '../monitor/telemetry.ts';
import type { RunDetails, StressRun } from './api.ts';
import { workloads } from './labels.ts';

const temperatureBands = [
    [0, '#2469b0', '<30'], [30, '#188044', '30–49'], [50, '#986006', '50–89'], [90, '#c03437', '≥90 °C'],
] as const;
const temperatureColor = (value: number) => temperatureBands[value >= 90 ? 3 : value >= 50 ? 2 : value >= 30 ? 1 : 0][1];
const chartMetrics = [
    ['cpu_temperature', 'CPU', '°C', '#188044', false], ['gpu_temperature', 'GPU', '°C', '#986006', true],
    ['cpu_power', 'CPU 功耗', 'W', '#2469b0', false], ['gpu_power', 'GPU 功耗', 'W', '#7555bc', false],
    ['cpu_usage', 'CPU 利用率', '%', '#188044', true], ['gpu_usage', 'GPU 利用率', '%', '#b24c10', true],
] as const;
const phaseColors = {
    cpu: '#e9f3ff', cache: '#e8f5f6', ram: '#edf6f0', gpu: '#f0edfa',
    vram: '#f6edf7', disk: '#fff3e2', power: '#f9ece9', transient: '#edf1f6',
};
type Trace = { label: string; unit: string; color: string; dashed: boolean; points: Point[]; peak?: number | null };
type PhaseBand = { start: number; end: number; color: string; label: string };

export function duration(seconds: number) {
    const value = Math.max(0, Math.floor(seconds));
    const hours = Math.floor(value / 3600);
    const pad = (part: number) => String(part).padStart(2, '0');
    return (hours ? hours + ':' : '') + pad(Math.floor(value / 60) % 60) + ':' + pad(value % 60);
}

export function RunCharts({ details, run, gpu, cpu, full }: {
    details?: RunDetails; run: StressRun; gpu?: string; cpu: string; full: boolean;
}) {
    const [cursor, setCursor] = useState<number | null>(null);
    const startedAt = Date.parse(run.started_at);
    const end = Math.max(1, Math.round(run.finished_at ? Date.parse(run.finished_at) - startedAt : run.elapsed_seconds * 1000));
    const start = full ? 0 : Math.max(0, end - 30_000);
    const visibleCursor = cursor !== null && cursor >= start && cursor <= end ? cursor : null;
    const traces = useMemo(() => {
        const series = details?.series ?? [];
        const gpuIds = [...new Set(series.filter(item => item.metric_id.startsWith('gpu_')).map(item => item.device_id))];
        const hardwareGpuIds = gpuIds.filter(id => !id.startsWith('gpu-pdh-'));
        const historicalGpu = hardwareGpuIds.length === 1 ? hardwareGpuIds[0] : gpuIds.length === 1 ? gpuIds[0] : undefined;
        const recordedGpu = gpu && gpuIds.includes(gpu) ? gpu : historicalGpu;
        return chartMetrics.map(([id, label, unit, color, dashed]): Trace => {
            const target = id.startsWith('gpu_') ? recordedGpu : cpu;
            const data = series.find(item => item.metric_id === id && item.device_id === target);
            const points = (data?.samples ?? []).flatMap<Point>(sample => sample.sampled_at_ms == null ? [] : [{
                t: sample.sampled_at_ms - startedAt, v: sample.status === 'read' ? sample.value : null,
            }]);
            return { label, unit, color, dashed, points, peak: data?.peak };
        });
    }, [details, startedAt, cpu, gpu]);
    const [temperature, load] = useMemo(() => [traces.slice(0, 2), traces.slice(2)], [traces]);
    const phases = useMemo(() => run.phases.flatMap<PhaseBand>(phase => phase.started_at ? [{
        start: Date.parse(phase.started_at) - startedAt,
        end: phase.finished_at ? Date.parse(phase.finished_at) - startedAt : end,
        color: phaseColors[phase.test],
        label: (run.configuration.cycles > 1 ? `第 ${phase.cycle} 轮 · ` : '') + workloads[phase.test][0],
    }] : []), [run.phases, run.configuration.cycles, startedAt, end]);
    const gap = full ? Math.max(7500, (details?.bucket_ms ?? 1) * 2) : 7500;
    const chart = { start, end, phases, gap, cursor: visibleCursor, setCursor };
    const cpuAverage = details?.series.find(item => item.metric_id === 'cpu_frequency' && item.device_id === cpu)?.average;
    return <>
        <div className="stress-trends">
            <TrendChart {...chart} title="温度" traces={temperature} />
            <TrendChart {...chart} title="功耗与利用率" traces={load} dualAxis />
        </div>
        {!details && <p className="stress-trend-status" role="status">正在读取采样数据…</p>}
        <div className="stress-peaks">
            {traces.slice(0, 4).map(({ label, unit, peak }, index) =>
                <span key={label + unit}>{index < 2 ? `${label} 最高温度` : `${label}峰值`}
                    <strong style={{ color: index < 2 && peak != null ? temperatureColor(peak) : undefined }}>{formatReading(peak, unit)}</strong></span>)}
            <span>CPU 平均频率 <strong>{formatReading(cpuAverage == null ? null : cpuAverage / 1000, 'GHz')}</strong></span>
        </div>
    </>;
}

function TrendChart({ title, traces, dualAxis = false, start, end, gap, phases, cursor, setCursor }: {
    title: string; traces: Trace[]; dualAxis?: boolean; start: number; end: number; gap: number; phases: PhaseBand[];
    cursor: number | null; setCursor: (time: number | null) => void;
}) {
    const plot = useRef<HTMLCanvasElement>(null);
    const left = 46, right = 46, top = 14, bottom = 31;
    const span = end - start;
    const clamp = (stamp: number) => Math.max(start, Math.min(end, stamp));
    const lines = useMemo(() => traces.map(trace => ({ ...trace, visible: trace.points.filter(point => point.t >= start && point.t <= end) })), [traces, start, end]);
    const highest = traces.filter(trace => trace.unit !== '%').reduce((max, trace) => Math.max(max, trace.peak ?? 0), 0);
    const maximum = dualAxis ? Math.max(100, Math.ceil(highest * 1.2 / 50) * 50) : Math.max(100, Math.ceil(highest / 25) * 25);
    const readings = lines.map(trace => ({ trace, point: cursor == null ? trace.visible.at(-1) : nearestPoint(trace.visible, cursor, gap / 2) }));
    const guide = cursor == null ? null : (cursor - start) / span;
    const phaseLabel = cursor == null ? undefined : phases.find(phase => cursor >= phase.start && cursor < phase.end)?.label;

    useEffect(() => {
        const canvas = plot.current;
        const ctx = canvas?.getContext('2d');
        if (!canvas || !ctx) return;
        const draw = () => {
            const width = canvas.clientWidth;
            const height = canvas.clientHeight;
            const plotWidth = width - left - right;
            const baseline = height - bottom;
            const plotHeight = baseline - top;
            if (plotWidth < 1 || plotHeight < 1) return;
            const dpr = globalThis.devicePixelRatio || 1;
            canvas.width = Math.round(width * dpr);
            canvas.height = Math.round(height * dpr);
            ctx.scale(dpr, dpr);
            const x = (stamp: number) => left + (stamp - start) / span * plotWidth;
            const y = (value: number, max = maximum) => baseline - Math.max(0, Math.min(1, value / max)) * plotHeight;
            ctx.fillStyle = '#f5f8fc';
            ctx.fillRect(left, top, plotWidth, plotHeight);
            ctx.font = '11px Consolas, monospace';
            ctx.textBaseline = 'middle';
            for (const phase of phases) {
                const from = x(Math.max(start, phase.start)), to = x(Math.min(end, phase.end));
                if (to <= from) continue;
                ctx.fillStyle = phase.color;
                ctx.fillRect(from, top, to - from, plotHeight);
                ctx.fillStyle = '#53677c';
                ctx.textAlign = 'left';
                if (to - from > 55) ctx.fillText(phase.label, from + 5, top + 9, to - from - 10);
            }
            ctx.strokeStyle = '#d6e1ec';
            ctx.fillStyle = '#4c6078';
            for (let tick = 0; tick <= 5; tick++) {
                const lineY = y(maximum * tick / 5);
                ctx.beginPath();
                ctx.moveTo(left, lineY + 0.5);
                ctx.lineTo(width - right, lineY + 0.5);
                ctx.stroke();
                ctx.textAlign = 'right';
                ctx.fillText(String(maximum * tick / 5), left - 7, lineY);
                if (dualAxis) {
                    ctx.textAlign = 'left';
                    ctx.fillText(String(tick * 20), width - right + 7, lineY);
                }
            }
            const steps = [5, 10, 15, 30, 60, 120, 300, 900, 1800, 3600, 7200, 14400, 28800];
            const wanted = span / Math.max(1, Math.floor(plotWidth / 72)) / 1000;
            const interval = (steps.find(step => step >= wanted) ?? steps.at(-1)!) * 1000;
            ctx.textAlign = 'center';
            for (let tick = Math.ceil(start / interval) * interval; tick <= end; tick += interval) {
                const lineX = x(tick);
                ctx.beginPath();
                ctx.moveTo(lineX + 0.5, top);
                ctx.lineTo(lineX + 0.5, baseline);
                ctx.stroke();
                ctx.fillText(duration(tick / 1000), lineX, baseline + 13);
            }
            ctx.fillText('运行用时', left + plotWidth / 2, height - 6);
            const axisLabel = (label: string, at: number, rotation: number) => {
                ctx.save();
                ctx.translate(at, top + plotHeight / 2);
                ctx.rotate(rotation);
                ctx.fillText(label, 0, 0);
                ctx.restore();
            };
            axisLabel(dualAxis ? '功耗 (W)' : '温度 (°C)', 8, -Math.PI / 2);
            if (dualAxis) axisLabel('利用率 (%)', width - 8, Math.PI / 2);
            const thermalStroke = ctx.createLinearGradient(0, baseline, 0, top);
            temperatureBands.forEach(([low, color], index) => {
                thermalStroke.addColorStop(low / maximum, color);
                thermalStroke.addColorStop((temperatureBands[index + 1]?.[0] ?? maximum) / maximum, color);
            });
            ctx.lineJoin = 'round';
            ctx.lineCap = 'round';
            for (const line of lines) {
                const yPoint = (point: Point) => y(point.v!, line.unit === '%' ? 100 : maximum);
                const dot = (point: Point, radius: number) => {
                    ctx.beginPath();
                    ctx.arc(x(point.t), yPoint(point), radius, 0, Math.PI * 2);
                    ctx.fillStyle = dualAxis ? line.color : temperatureColor(point.v!);
                    ctx.fill();
                };
                ctx.strokeStyle = dualAxis ? line.color : thermalStroke;
                ctx.lineWidth = line.dashed ? 1.55 : 1.9;
                ctx.setLineDash(line.dashed ? [5, 3] : []);
                for (const segment of splitSegments(line.visible, gap)) {
                    const points = bucketExtrema(segment, { start_ms: start, end_ms: end }, plotWidth);
                    if (points.length === 1) { dot(points[0], 2); continue; }
                    ctx.beginPath();
                    ctx.moveTo(x(points[0].t), yPoint(points[0]));
                    for (const point of points.slice(1)) ctx.lineTo(x(point.t), yPoint(point));
                    ctx.stroke();
                }
                const latest = line.visible.at(-1);
                if (latest?.v != null && Number.isFinite(latest.v)) dot(latest, 2.8);
            }
        };
        const observer = new ResizeObserver(draw);
        observer.observe(canvas);
        globalThis.addEventListener('resize', draw);
        draw();
        return () => { observer.disconnect(); globalThis.removeEventListener('resize', draw); };
    }, [start, end, span, lines, phases, gap, maximum, dualAxis]);

    return <article className="stress-trend" aria-label={title}>
        <div className="stress-trend-legend">
            <h4>{title}</h4>
            {readings.map(({ trace, point }) => {
                const value = point?.v;
                const color = !dualAxis && value != null ? temperatureColor(value) : trace.color;
                return <span key={trace.label}><i style={{ borderColor: color, borderTopStyle: trace.dashed ? 'dashed' : 'solid' }} aria-hidden="true" />
                    {trace.label} <strong style={{ color }}>{formatReading(value, trace.unit)}</strong></span>;
            })}
            {!dualAxis && <div className="stress-temperature-bands" aria-label="温度色阶">
                {temperatureBands.map(([limit, color, label]) => <span key={limit}><i style={{ backgroundColor: color }} aria-hidden="true" />{label}</span>)}
            </div>}
        </div>
        <div className="stress-trend-plot">
            <canvas ref={plot} tabIndex={0} aria-label={`${title}趋势，使用方向键查看采样`}
                aria-keyshortcuts="ArrowLeft ArrowRight Home End Escape"
                onPointerMove={event => {
                    const rect = event.currentTarget.getBoundingClientRect();
                    const offset = event.clientX - rect.left - left;
                    const width = rect.width - left - right;
                    if (offset < 0 || offset > width || event.clientY - rect.top < top || event.clientY - rect.top > rect.height - bottom) setCursor(null);
                    else setCursor(Math.round(start + offset / width * span));
                }} onPointerLeave={() => setCursor(null)} onBlur={() => setCursor(null)}
                onKeyDown={event => {
                    const step = Math.max(1000, Math.round(span / 120_000) * 1000);
                    const at = cursor ?? end;
                    switch (event.key) {
                        case 'ArrowLeft': setCursor(clamp(at - step)); break;
                        case 'ArrowRight': setCursor(clamp(at + step)); break;
                        case 'Home': setCursor(start); break;
                        case 'End': setCursor(end); break;
                        case 'Escape': setCursor(null); break;
                        default: return;
                    }
                    event.preventDefault();
                }} />
            {guide != null && <div className="stress-trend-guides" style={{ top, bottom, left, right }} aria-hidden="true">
                <div className="stress-trend-cursor" style={{ left: `${guide * 100}%` }} />
                {readings.map(({ trace, point }) => point?.v != null && <i className="stress-trend-dot" key={trace.label} style={{
                    left: `${(point.t - start) / span * 100}%`,
                    bottom: `${Math.max(0, Math.min(100, point.v * 100 / (trace.unit === '%' ? 100 : maximum)))}%`,
                    backgroundColor: dualAxis ? trace.color : temperatureColor(point.v),
                }} />)}
                <div className="stress-trend-tooltip" style={{ left: `${guide * 100}%`, transform: guide > 0.5 ? 'translateX(calc(-100% - 7px))' : 'translateX(7px)' }}>
                    <div>{duration(cursor! / 1000)} {phaseLabel}</div>
                    {readings.map(({ trace, point }) => <div key={trace.label}><span>{trace.label}</span><strong>{formatReading(point?.v, trace.unit)}</strong></div>)}
                </div>
            </div>}
        </div>
    </article>;
}
