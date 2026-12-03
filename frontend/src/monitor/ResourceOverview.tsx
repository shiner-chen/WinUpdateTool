import { useEffect, useRef, useState } from 'react';
import type { ReactNode } from 'react';
import { errorMessage, queryStatus } from '../shared.ts';

const sampleInterval = 2_000;
const historyWindow = 60_000;
const colors = { cpu: '#00758d', memory: '#b66500', disk: '#6250c7', receive: '#13734a', send: '#2259b1' };

type Sample = {
    sampled_at_ms: number;
    warming_up: boolean;
    cpu_pct: number | null;
    memory: { used_bytes: number; total_bytes: number } | null;
    disk_pct: number | null;
    system_volume: { name: string; free_bytes: number; total_bytes: number } | null;
    network: { receive_bps: number; send_bps: number } | null;
};

type Series = { color: string; value: (sample: Sample) => number | null | undefined };
const cpu: Series = { color: colors.cpu, value: sample => sample.cpu_pct };
const memory: Series = { color: colors.memory, value: sample => memoryPercent(sample) };
const disk: Series = { color: colors.disk, value: sample => sample.disk_pct };
const receive: Series = { color: colors.receive, value: sample => sample.network?.receive_bps };
const send: Series = { color: colors.send, value: sample => sample.network?.send_bps };

function memoryPercent(sample?: Sample) {
    return sample?.memory ? sample.memory.used_bytes / sample.memory.total_bytes * 100 : null;
}

function number(value: number) {
    return value.toLocaleString('zh-CN', { maximumFractionDigits: 1 });
}

function formatBytes(bytes: number, rate = false) {
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    const index = bytes > 0 ? Math.min(units.length - 1, Math.max(0, Math.floor(Math.log10(bytes) / 3))) : 0;
    return number(bytes / 1000 ** index) + ' ' + units[index] + (rate ? '/s' : '');
}

function percent(value?: number | null) {
    return value == null ? '—' : Math.round(value) + '%';
}

function Sparkline({ history, series, maxValue, label }: {
    history: Sample[];
    series: Series[];
    maxValue?: number;
    label: string;
}) {
    const canvas = useRef<HTMLCanvasElement>(null);

    useEffect(() => {
        const plot = canvas.current;
        const context = plot?.getContext('2d');
        if (!plot || !context) return;
        const draw = () => {
            const width = plot.clientWidth;
            const height = plot.clientHeight;
            if (!width || !height) return;
            const scale = window.devicePixelRatio || 1;
            plot.width = Math.round(width * scale);
            plot.height = Math.round(height * scale);
            context.scale(scale, scale);
            const baseline = height - 3;
            context.fillStyle = '#e6edf3';
            context.fillRect(0, baseline, width, 1);
            const latest = history.at(-1)?.sampled_at_ms;
            if (latest === undefined) return;
            const start = latest - historyWindow;
            const maximum = maxValue ?? Math.max(1, ...series.flatMap(line => history.map(sample => line.value(sample) ?? 0)));
            for (const line of series) {
                const groups: { x: number; y: number }[][] = [];
                let group: { x: number; y: number }[] = [];
                let lastTime = -Infinity;
                for (const sample of history) {
                    const value = line.value(sample);
                    if (value == null || sample.sampled_at_ms - lastTime > sampleInterval * 2.5) {
                        if (group.length) groups.push(group);
                        group = [];
                    }
                    if (value == null) continue;
                    const x = 3 + (sample.sampled_at_ms - start) / historyWindow * (width - 6);
                    const y = baseline - Math.min(1, Math.max(0, value / maximum)) * (height - 7);
                    group.push({ x, y });
                    lastTime = sample.sampled_at_ms;
                }
                if (group.length) groups.push(group);

                const fill = context.createLinearGradient(0, 0, 0, baseline);
                fill.addColorStop(0, line.color + '40');
                fill.addColorStop(1, line.color + '03');
                context.strokeStyle = line.color;
                context.lineWidth = 2;
                for (const points of groups) {
                    const first = points[0];
                    if (points.length === 1) {
                        context.fillStyle = line.color;
                        context.beginPath();
                        context.arc(first.x, first.y, 2, 0, 2 * Math.PI);
                        context.fill();
                        continue;
                    }
                    context.beginPath();
                    context.moveTo(first.x, first.y);
                    for (const point of points.slice(1)) context.lineTo(point.x, point.y);
                    context.stroke();
                    context.lineTo(points.at(-1)!.x, baseline);
                    context.lineTo(first.x, baseline);
                    context.closePath();
                    context.fillStyle = fill;
                    context.fill();
                }
            }
        };
        draw();
        const observer = new ResizeObserver(draw);
        observer.observe(plot);
        return () => observer.disconnect();
    }, [history, series, maxValue]);

    return <canvas ref={canvas} className="resource-sparkline" role="img" aria-label={label + ' · 最近 1 分钟趋势'} />;
}

function ResourceCard({ title, mark, tone, value, children, history, series, maxValue, priority }: {
    title: string;
    mark: ReactNode;
    tone: string;
    value?: ReactNode;
    children: ReactNode;
    history: Sample[];
    series: Series[];
    maxValue?: number;
    priority?: boolean;
}) {
    return <article className={'card resource-card resource-' + tone}>
        <header>
            <h3><span className="resource-icon" aria-hidden="true">{mark}</span>{title}</h3>
            {value != null && <strong className={'resource-value' + (priority ? ' resource-warning' : '')}>{value}</strong>}
        </header>
        <Sparkline history={history} series={series} maxValue={maxValue} label={title} />
        <div className="resource-caption">{children}</div>
    </article>;
}

let request: Promise<Sample> | undefined;
function requestSample() {
    request ??= queryStatus<Sample>('system/performance').then(result => result.data)
        .finally(() => { request = undefined; });
    return request;
}

export function ResourceOverview({ active, paused, refresh }: { active: boolean; paused: boolean; refresh: number }) {
    const [history, setHistory] = useState<Sample[]>([]);
    const [error, setError] = useState('');
    const [busy, setBusy] = useState(false);
    const lastManual = useRef(refresh);

    useEffect(() => {
        const manual = lastManual.current !== refresh;
        lastManual.current = refresh;
        if (!active || (paused && !manual)) return;
        let stopped = false;
        let timer: number | undefined;
        const poll = async () => {
            setBusy(true);
            try {
                const data = await requestSample();
                if (!stopped) {
                    setHistory(items => [...items.filter(item => item.sampled_at_ms < data.sampled_at_ms &&
                        item.sampled_at_ms >= data.sampled_at_ms - historyWindow), data].slice(-61));
                    setError('');
                }
            } catch (failure) {
                if (!stopped) setError(errorMessage(failure));
            } finally {
                if (!stopped) {
                    setBusy(false);
                    if (!paused || dataNeedsBaseline()) timer = window.setTimeout(poll, sampleInterval);
                }
            }
        };
        // A paused manual refresh can take a second reading for interval-based counters.
        let retryBaseline = manual && paused;
        function dataNeedsBaseline() {
            if (!retryBaseline) return false;
            retryBaseline = false;
            return true;
        }
        void poll();
        return () => {
            stopped = true;
            window.clearTimeout(timer);
            setBusy(false);
        };
    }, [active, paused, refresh]);

    const sample = history.at(-1);
    const maxCpu = Math.max(-1, ...history.map(item => item.cpu_pct ?? -1));
    const used = memoryPercent(sample);
    const volume = sample?.system_volume;
    const waiting = !sample || sample.warming_up;
    const speed = sample?.network;
    const missing = waiting && !error ? '等待采样' : '数据不可用';

    return <section className="resource-overview" aria-labelledby="resource-heading">
        <div className="resource-heading">
            <h3 id="resource-heading">实时资源</h3>
            <p role="status">{error ? '采集失败' : paused ? '自动采样已暂停' : '约 2 秒更新一次'}
                {sample && ' · ' + new Date(sample.sampled_at_ms).toLocaleTimeString('zh-CN')}
            </p>
        </div>
        {error && <p className="monitor-notice" role="alert">{error}{sample && ' · 显示上一次采样'}</p>}
        <div className="resource-grid" aria-busy={!sample && busy}>
            <ResourceCard title="CPU" mark="▦" tone="cpu" value={percent(sample?.cpu_pct)}
                history={history} series={[cpu]} maxValue={100}>
                {maxCpu >= 0 ? '近一分钟峰值 ' + percent(maxCpu) : missing}
            </ResourceCard>
            <ResourceCard title="内存" mark="▤" tone="memory" value={percent(used)} priority={used != null && used >= 80}
                history={history} series={[memory]} maxValue={100}>
                {sample?.memory ? '已用 ' + formatBytes(sample.memory.used_bytes) + ' / ' + formatBytes(sample.memory.total_bytes) : missing}
            </ResourceCard>
            <ResourceCard title="磁盘活动" mark="▱" tone="disk" value={percent(sample?.disk_pct)}
                history={history} series={[disk]} maxValue={100}>
                {volume ? <>
                    <span className="resource-capacity" aria-hidden="true">
                        <span style={{ width: (100 - volume.free_bytes / volume.total_bytes * 100) + '%' }} />
                    </span>
                    {volume.name} 可用 {formatBytes(volume.free_bytes)} / {formatBytes(volume.total_bytes)}
                </> : missing}
            </ResourceCard>
            <ResourceCard title="网络" mark="⇅" tone="network" history={history} series={[receive, send]}>
                {speed ? <span className="resource-network-rates">
                    <span>↓ 接收 {formatBytes(speed.receive_bps, true)}</span>
                    <span>↑ 发送 {formatBytes(speed.send_bps, true)}</span>
                </span> : missing}
            </ResourceCard>
        </div>
    </section>;
}
