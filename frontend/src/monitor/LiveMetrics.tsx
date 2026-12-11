import { useEffect, useMemo, useRef, useState } from 'react';
import type { CSSProperties } from 'react';
import type { Machine } from '../diagnostic/types.ts';
import { bucketExtrema, nearestPoint, rangeFor, splitSegments } from './chart.ts';
import type { Point, TimeWindow } from './chart.ts';
import { formatReading, liveWindowMs, readingFor, readingForDisplay, readingStatus, sampleTime } from './telemetry.ts';
import type { Reading, Telemetry, ViewWindow } from './telemetry.ts';

const colors = { green: '#137b52', blue: '#2469b0', amber: '#9a5d09', purple: '#7555bc', rose: '#b44478', teal: '#087e87' };
type Metric = readonly [id: string, title: string, unit: string, max: number, color: string, device: 'cpu' | 'system' | 'gpu' | 'disk'];
const metrics: Metric[] = [
    ['cpu_temperature', 'CPU 温度', '°C', 100, colors.green, 'cpu'],
    ['cpu_usage', 'CPU 利用率', '%', 100, colors.green, 'cpu'],
    ['cpu_power', 'CPU 功耗', 'W', 250, colors.amber, 'cpu'],
    ['cpu_frequency', 'CPU 频率', 'MHz', 6000, colors.purple, 'cpu'],
    ['gpu_temperature', 'GPU 温度', '°C', 100, colors.blue, 'gpu'],
    ['gpu_usage', 'GPU 利用率', '%', 100, colors.blue, 'gpu'],
    ['gpu_power', 'GPU 功耗', 'W', 500, colors.amber, 'gpu'],
    ['gpu_hotspot', 'GPU 热点', '°C', 115, colors.rose, 'gpu'],
    ['gpu_memory_temperature', '显存结温', '°C', 115, colors.purple, 'gpu'],
    ['vrm_temperature', 'VRM 温度', '°C', 110, colors.amber, 'cpu'],
    ['disk_temperature', '磁盘温度', '°C', 90, colors.green, 'disk'],
    ['cpu_fan', 'CPU 风扇', 'RPM', 3000, colors.blue, 'cpu'],
    ['memory_usage', '内存使用率', '%', 100, colors.amber, 'system'],
    ['disk_usage', '磁盘活动率', '%', 100, colors.purple, 'system'],
    ['network_receive', '网络吞吐', 'B/s', 1, colors.teal, 'system'],
];
const emptySamples: Reading[] = [];
const inset = { left: 40, right: 4, top: 8, bottom: 9 };
const chartNumber = new Intl.NumberFormat('zh-CN', { maximumFractionDigits: 1, useGrouping: false });
type ChartPoint = Point & { reading: Reading };
type ChartSeries = { color: string; label?: string; current?: Reading; samples: Reading[] };
const compactRate = new Intl.NumberFormat('en', { notation: 'compact', maximumFractionDigits: 1 });

function formatRate(value: number | null | undefined) {
    if (value == null || !Number.isFinite(value)) return '—';
    if (value >= 1e9) return formatReading(value / 1e9, 'GB/s');
    if (value >= 1e6) return formatReading(value / 1e6, 'MB/s');
    if (value >= 1e3) return formatReading(value / 1e3, 'KB/s');
    return formatReading(value, 'B/s');
}

function formatCapacity(bytes: number) {
    return bytes >= 2 ** 40 ? formatReading(bytes / 2 ** 40, 'TiB') : formatReading(bytes / 2 ** 30, 'GiB');
}

export function ChartCard({ metric, traces, window, cursor, setCursor, deviceName, loading, caption, gapMs = 3000 }: {
    metric: Metric; traces: ChartSeries[]; window: TimeWindow; cursor: number | null;
    setCursor: (time: number | null) => void; deviceName?: string; loading: boolean; caption?: string; gapMs?: number;
}) {
    const [, title, unit, max, color] = metric;
    const plot = useRef<HTMLCanvasElement>(null);
    const { start_ms: start, end_ms: end } = window;
    const span = Math.max(1, end - start);
    const lines = useMemo(() => traces.map(trace => {
        const points = trace.samples.flatMap<ChartPoint>(reading => {
            const t = reading.sampled_at_ms;
            if (t == null || t < start || t > end) return [];
            return [{ t, v: reading.status === 'read' ? reading.value : null, reading }];
        }).sort((a, b) => a.t - b.t);
        return { ...trace, points, segments: splitSegments(points, gapMs) };
    }), [traces, start, end, gapMs]);
    const limits = useMemo(() => rangeFor(max, lines.flatMap(line => line.points)), [max, lines]);
    const ticks = [limits.max, (limits.min + limits.max) / 2, limits.min];
    const format = unit === 'B/s' ? formatRate : (value: number | null | undefined) => formatReading(value, unit);
    const display = lines.map(line => {
        const inspected = cursor == null ? line.current : nearestPoint(line.points, cursor, gapMs / 2)?.reading;
        const status = inspected?.status ?? (loading ? 'warming_up' : 'unavailable');
        const value = status === 'read' || (cursor == null && status === 'stale') ? inspected?.value : null;
        const context = status === 'read' ? inspected?.source : readingStatus[status];
        return { ...line, status, value: format(value), context };
    });
    const detail = (cursor == null ? [...new Set(display.map(line => line.context))]
        : display.map(line => [line.label, line.value, line.context].filter(Boolean).join(' '))).filter(Boolean).join(' · ');
    const label = deviceName ? `${title} · ${deviceName}` : title;
    useEffect(() => {
        const canvas = plot.current;
        const context = canvas?.getContext('2d');
        if (!canvas || !context) return;
        const draw = () => {
            const width = canvas.clientWidth;
            const height = canvas.clientHeight;
            if (width <= inset.left + inset.right || height <= inset.top + inset.bottom) return;
            const scale = windowDeviceScale();
            canvas.width = Math.round(width * scale);
            canvas.height = Math.round(height * scale);
            context.scale(scale, scale);
            const baseline = height - inset.bottom;
            const plotWidth = width - inset.left - inset.right;
            const plotHeight = baseline - inset.top;
            const x = (time: number) => inset.left + (time - start) / span * plotWidth;
            const y = (value: number) => baseline - (value - limits.min) / (limits.max - limits.min) * plotHeight;
            context.strokeStyle = '#e4ebf2';
            context.fillStyle = '#50657a';
            context.font = '11px "Cascadia Mono", Consolas, monospace';
            context.textAlign = 'right';
            context.textBaseline = 'middle';
            for (const tick of [limits.max, (limits.min + limits.max) / 2, limits.min]) {
                const lineY = y(tick);
                context.beginPath();
                context.moveTo(inset.left, lineY + 0.5);
                context.lineTo(width - inset.right, lineY + 0.5);
                context.stroke();
                context.fillText(unit === 'B/s' ? compactRate.format(tick) : chartNumber.format(tick), inset.left - 7, lineY);
            }
            context.lineWidth = 1.65;
            context.lineJoin = 'round';
            context.lineCap = 'round';
            for (const line of lines) {
                const fill = context.createLinearGradient(0, inset.top, 0, baseline);
                fill.addColorStop(0, line.color + '34');
                fill.addColorStop(1, line.color + '0b');
                context.strokeStyle = line.color;
                context.setLineDash(line.label === '发送' ? [4, 3] : []);
                for (const segment of line.segments) {
                    const samples = bucketExtrema(segment, { start_ms: start, end_ms: end }, plotWidth);
                    const first = samples[0];
                    const last = samples[samples.length - 1];
                    context.beginPath();
                    if (samples.length === 1) {
                        context.arc(x(first.t), y(first.v ?? 0), 2.4, 0, Math.PI * 2);
                        context.fillStyle = line.color;
                        context.fill();
                        continue;
                    }
                    context.moveTo(x(first.t), y(first.v ?? 0));
                    for (const point of samples.slice(1)) context.lineTo(x(point.t), y(point.v ?? 0));
                    context.stroke();
                    if (lines.length > 1) continue;
                    context.lineTo(x(last.t), baseline);
                    context.lineTo(x(first.t), baseline);
                    context.closePath();
                    context.fillStyle = fill;
                    context.fill();
                }
            }
        };
        const observer = new ResizeObserver(draw);
        observer.observe(canvas);
        globalThis.addEventListener('resize', draw);
        draw();
        return () => {
            observer.disconnect();
            globalThis.removeEventListener('resize', draw);
        };
    }, [end, limits, lines, span, start, unit]);

    const step = Math.max(1000, Math.round(span / 120_000) * 1000);
    const clamp = (time: number) => Math.max(start, Math.min(end, time));
    const styles = { '--trace': color, '--cursor-x': `${cursor == null ? 100 : ((clamp(cursor) - start) / span * 100)}%` } as CSSProperties;
    return <article className="monitor-chart" style={styles} aria-label={label}>
        <header>
            <div className="monitor-chart-title">
                <h4>{title}</h4>
                {deviceName && <small title={deviceName}>{deviceName}</small>}
                {caption && <small title={caption}>{caption}</small>}
            </div>
            <div className="monitor-chart-values">
                {display.map(line => <div key={line.color} style={{ '--trace': line.color } as CSSProperties}>
                    {line.label && <span>{line.label} </span>}
                    <strong className={line.status === 'stale' ? 'monitor-chart-stale' : undefined}>{line.value}</strong>
                </div>)}
            </div>
        </header>
        <div className="monitor-chart-plot">
            <canvas ref={plot} tabIndex={0} aria-label={`${label}趋势，${ticks[2]} 到 ${ticks[0]} ${unit}。使用方向键查看采样。`}
                aria-keyshortcuts="ArrowLeft ArrowRight Home End Escape"
                onPointerMove={event => {
                    const box = event.currentTarget.getBoundingClientRect();
                    const fraction = (event.clientX - box.left - inset.left) / Math.max(1, box.width - inset.left - inset.right);
                    setCursor(clamp(Math.round(start + fraction * span)));
                }} onPointerLeave={() => setCursor(null)} onBlur={() => setCursor(null)}
                onKeyDown={event => {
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
            {cursor != null && <div className="monitor-chart-cursor" aria-hidden="true"><span /></div>}
        </div>
        <p className="monitor-chart-detail" title={detail}>{detail || '　'}</p>
    </article>;
}

function windowDeviceScale() { return globalThis.devicePixelRatio || 1; }

const sensorGroups: { title: string; metrics: [id: string, label: string, reservedDevice?: string][] }[] = [
    { title: '温度', metrics: [
        ['cpu_temperature', 'CPU 封装温度'],
        ['cpu_core_temperature', '核心温度'],
        ['dimm_temperature', '内存条温度'],
        ['gpu_temperature', 'GPU 温度'],
        ['gpu_hotspot', 'GPU 热点温度'],
        ['gpu_memory_temperature', '显存结温'],
        ['vrm_temperature', 'VRM 温度'],
        ['disk_temperature', '磁盘温度'],
        ['pch_temperature', 'PCH 温度', 'Intel PCH'],
        ['board_temperature_1', '主板温度 1', 'ITE IT8786F'],
        ['board_temperature_2', '主板温度 2', 'ITE IT8786F'],
    ] },
    { title: '电压', metrics: [
        ['cpu_core_vid', '核心 VID（请求电压）'],
        ['board_vcore', 'Vcore', 'ITE IT8786F'],
        ['cpu_vddq_tx', 'VDDQ TX', 'CPU 内存控制器'],
        ['board_vccp2', 'Vccp2', 'ITE IT8786F'],
        ['board_3v3', '+3.3 V', 'ITE IT8786F'],
        ['board_5vsb', '5VSB', 'ITE IT8786F'],
        ['board_vbat', 'VBAT', 'ITE IT8786F'],
    ] },
    { title: '风扇', metrics: [
        ['cpu_fan', 'CPU 风扇'],
        ['gpu_fan', 'GPU 风扇'],
        ['chassis_fan', '机箱风扇', 'ITE IT8786F'],
    ] },
];
type SensorRow = { id: string; label: string; device: string; reading?: Reading };
const sensorNameOrder = new Intl.Collator('zh-CN', { numeric: true });

function SensorDetails({ snapshot, windowType, online, reserve }: {
    snapshot?: Telemetry; windowType: ViewWindow; online: boolean; reserve: boolean;
}) {
    const names = new Map(snapshot?.devices.map(device => [device.id, device.name]));
    const now = windowType === 'live' ? (online ? snapshot?.sampled_at_ms : Date.now()) : undefined;
    const readings = (windowType === 'capture' ? snapshot?.series.map(series => series.samples.at(-1)) : snapshot?.readings) ?? [];
    const groups = sensorGroups.map(({ title, metrics }) => {
        const rows = metrics.flatMap<SensorRow>(([id, label, reservedDevice]) => {
            const matches = readings.flatMap(reading => {
                if (reading?.metric_id !== id) return [];
                return [{ label, id, device: names.get(reading.device_id) ?? reading.device_id,
                    reading: readingForDisplay(reading, now) ?? reading }];
            }).sort((left, right) => sensorNameOrder.compare(left.device, right.device));
            return matches.length || !reserve || !reservedDevice ? matches
                : [{ label, id, device: reservedDevice, reading: undefined }];
        });
        return { title, rows };
    }).filter(group => group.rows.length);
    if (!groups.length) return null;
    return <details className="monitor-sensor-details">
        <summary>传感器明细</summary>
        <div className="monitor-sensor-groups">
            {groups.map(({ title, rows }) => <section key={title} className="monitor-sensor-group">
                <h4>{title}</h4>
                <div className="monitor-sensor-scroll"><table aria-label={title}>
                    <thead><tr><th scope="col">指标</th><th scope="col">设备</th><th scope="col">读数</th><th scope="col">状态</th></tr></thead>
                    <tbody>{rows.map(({ id, label, reading, device }) => <tr key={id + ':' + (reading?.device_id ?? '')}>
                        <td>{label}</td><td>{device}</td>
                        <td>{reading?.status === 'read' ? formatReading(reading.value, reading.unit) : '—'}</td>
                        <td>{reading ? readingStatus[reading.status] : '暂不可读'}</td>
                    </tr>)}</tbody>
                </table></div>
            </section>)}
        </div>
    </details>;
}

export function LiveMetrics({ snapshot, windowType, gpu, disk, loading, online, machine }: {
    snapshot?: Telemetry; windowType: ViewWindow; gpu?: string; disk?: string; loading: boolean; online: boolean; machine?: Machine;
}) {
    const [cursor, setCursor] = useState<number | null>(null);
    const timeWindow = snapshot?.window ?? { start_ms: Date.now() - liveWindowMs, end_ms: Date.now() };
    const devices = { cpu: snapshot?.devices.find(device => device.kind === 'cpu')?.id ?? 'cpu', system: 'system', gpu, disk };
    const resources = windowType === 'live' ? snapshot?.resources : undefined;
    const memory = resources?.memory;
    const volume = resources?.system_volume;
    const reserveSensors = windowType === 'live' && [snapshot?.summary?.model, machine?.model, machine?.board, machine?.bios]
        .some(value => value && /(?:^|[^a-z0-9])IMB-C47(?:$|[^a-z0-9])/i.test(value));
    const visibleCursor = cursor != null && cursor >= timeWindow.start_ms && cursor <= timeWindow.end_ms ? cursor : null;
    return <>
        <p className="monitor-chart-time" aria-live="off">
            {snapshot && <time dateTime={new Date(timeWindow.start_ms).toISOString()}>{sampleTime(timeWindow.start_ms)}</time>}
            {visibleCursor == null ? <span>{windowType === 'capture' ? '录制时间轴' : '实时采样时间轴'}</span>
                : <strong>游标 {sampleTime(visibleCursor)}</strong>}
            {snapshot && <time dateTime={new Date(timeWindow.end_ms).toISOString()}>{sampleTime(timeWindow.end_ms)}</time>}
        </p>
        <div className="monitor-chart-grid">
            {metrics.map(metric => {
                const [id, , , , , kind] = metric;
                const device = devices[kind];
                const name = (kind === 'gpu' || kind === 'disk') && device
                    ? snapshot?.devices.find(item => item.id === device)?.name : undefined;
                const traces = [seriesFor(id, metric[4], id === 'network_receive' ? '接收' : undefined)];
                if (id === 'network_receive') traces.push(seriesFor('network_send', colors.blue, '发送'));
                const caption = id === 'memory_usage' && memory ? `已用 ${formatCapacity(memory.used_bytes)} / ${formatCapacity(memory.total_bytes)}`
                    : id === 'disk_usage' && volume ? `${volume.name} 可用 ${formatCapacity(volume.free_bytes)} / ${formatCapacity(volume.total_bytes)}` : undefined;
                return <ChartCard key={id} metric={metric} traces={traces} window={timeWindow} caption={caption}
                    cursor={visibleCursor} setCursor={setCursor} deviceName={name} loading={loading} />;

                function seriesFor(metricId: string, color: string, label?: string): ChartSeries {
                    const samples = snapshot?.series.find(series => series.metric_id === metricId && series.device_id === device)?.samples ?? emptySamples;
                    const live = readingFor(snapshot, metricId, device);
                    const last = live?.status === 'stale' ? [...samples].reverse().find(sample => sample.status === 'read' && sample.value != null) : undefined;
                    const raw = windowType === 'capture' ? samples.at(-1)
                        : live?.status === 'stale' && last ? { ...last, status: 'stale' as const } : live;
                    const now = windowType === 'live' ? (online ? snapshot?.sampled_at_ms || Date.now() : Date.now()) : undefined;
                    return { color, label, samples, current: readingForDisplay(raw, now) };
                }
            })}
        </div>
        <SensorDetails snapshot={snapshot} windowType={windowType} online={online} reserve={reserveSensors} />
    </>;
}
