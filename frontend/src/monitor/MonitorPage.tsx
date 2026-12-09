import { useCallback, useEffect, useRef, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { errorMessage, queryStatus } from '../shared.ts';
import { getAlerts, voltageDeviation } from './model.ts';
import type { Disk, Metric, Sensor, Snapshot } from './model.ts';
import { ResourceOverview } from './ResourceOverview.tsx';
import './monitor.css';

const intervalMs = 15_000;
const historySeconds = 600;
const units = { temperature: '°C', fan: 'RPM', voltage: 'V' };
const statusLabels: Record<string, string> = {
    read: '接口有返回', unavailable: '不可用', denied: '权限不足', failed: '读取失败',
    missing: '工具未随包提供', timeout: '读取超时',
};
const diskHealth: Record<string, string> = {
    healthy: 'Windows 报告健康', warning: 'Windows 报告警告', unhealthy: 'Windows 报告异常', unknown: '状态未知',
};
let pending: Promise<Snapshot> | undefined;

function requestSnapshot() {
    pending ??= queryStatus<Snapshot>('system/monitor').then(result => result.data)
        .finally(() => { pending = undefined; });
    return pending;
}

function reading(value: number, digits = 1) {
    return value.toLocaleString('zh-CN', { maximumFractionDigits: digits });
}

function diskMetricValue(metric: Metric, unit: string) {
    const value = metric.value;
    if (typeof value === 'boolean') return value ? '是' : '否';
    if (unit === '字节') {
        const bytes = Number(value);
        if (bytes >= 1e12) return reading(bytes / 1e12, 3) + ' TB';
        if (bytes >= 1e9) return reading(bytes / 1e9, 3) + ' GB';
        if (bytes >= 1e6) return reading(bytes / 1e6, 3) + ' MB';
        if (bytes >= 1e3) return reading(bytes / 1e3, 3) + ' kB';
        return reading(bytes) + ' 字节';
    }
    if (typeof value === 'string') {
        return /^\d+$/.test(value) ? BigInt(value).toLocaleString('zh-CN') + ' ' + unit : value;
    }
    return reading(value) + ' ' + unit;
}

const diskMetrics = [
    ['temperature_c', '磁盘温度', '°C'],
    ['life_remaining_pct', '剩余寿命', '%'],
    ['power_on_hours', '通电时间', '小时'],
    ['power_cycle_count', '通电次数', '次'],
    ['unsafe_shutdowns', '异常断电', '次'],
    ['spare_pct', '可用备用空间', '%'],
    ['estimated_spare_pct', '估算可用备用空间', '%'],
    ['spare_threshold_pct', '备用空间告警阈值', '%'],
    ['reallocated_sectors', '重映射扇区', '个'],
    ['pending_sectors', '待处理扇区', '个'],
    ['offline_uncorrectable_sectors', '离线不可校正扇区', '个'],
    ['media_errors', '介质错误', '次'],
    ['retired_blocks', '已退役块', '个'],
    ['grown_bad_blocks', '新增坏块', '个'],
    ['program_failures', '闪存编程失败', '次'],
    ['erase_failures', '闪存擦除失败', '次'],
    ['reported_uncorrected', '已报告的不可校正错误', '次'],
    ['interface_crc_errors', '接口 CRC 错误', '次'],
    ['ata_errors', 'ATA 错误日志计数', '次'],
    ['error_log_entries', 'NVMe 错误日志条数', '条'],
    ['read_uncorrected', '不可校正读取错误', '次'],
    ['write_uncorrected', '不可校正写入错误', '次'],
    ['bytes_read', '累计读取', '字节'],
    ['bytes_written', '累计写入', '字节'],
    ['nand_bytes_written', '闪存累计写入', '字节'],
    ['predict_failure', 'SMART 预测故障', ''],
    ['critical_warning', 'NVMe SMART 警告位', ''],
];

function DiskCard({ disk }: { disk: Disk }) {
    const readings = diskMetrics.filter(([key]) => disk.metrics[key] !== undefined);
    return <article className="monitor-disk">
        <header>
            <div>
                <h4>{disk.model || '未知磁盘'}</h4>
                <p>{disk.bus_type} · {disk.media_type} · 磁盘 {disk.id}</p>
            </div>
            <span className="monitor-disk-health">{diskHealth[disk.health] ?? diskHealth.unknown}</span>
        </header>
        {readings.length ? <dl className="monitor-readings">
            {readings.map(([key, label, unit]) => {
                const metric = disk.metrics[key];
                if (!metric) return null;
                return <div key={key}>
                    <dt>{label}</dt>
                    <dd title={unit === '字节' ? String(metric.value) + ' 字节' : undefined}>
                        {diskMetricValue(metric, unit)}
                    </dd>
                    <small>{metric.source}</small>
                </div>;
            })}
        </dl> : <p className="monitor-empty">当前磁盘未提供可用的详细读数。</p>}
        <p className="monitor-muted">Windows 存储可靠性：{statusLabels[disk.storage_status] ?? '未知'}
            {disk.nvme_status && <> · NVMe SMART：{statusLabels[disk.nvme_status] ?? '未知'}</>}
            {disk.smartctl_status && <> · smartctl：{statusLabels[disk.smartctl_status] ?? '未知'}</>}
        </p>
    </article>;
}

function SensorGroup({ title, sensors, unit }: { title: string; sensors: Sensor[]; unit: string }) {
    return <section className="card monitor-panel">
        <h3>{title}</h3>
        {sensors.length ? <dl className="monitor-readings">
            {sensors.map(sensor => <div key={sensor.id}>
                <dt>{sensor.name}</dt>
                <dd>{reading(sensor.value, 3)} <span>{unit}</span></dd>
                <small>{sensor.source}</small>
                {sensor.nominal && <small>
                    标称 {sensor.nominal} V · 偏差 {reading(voltageDeviation(sensor.value, sensor.nominal), 2)}%
                </small>}
                {sensor.limit != null && <small>固件临界 {reading(sensor.limit)} °C</small>}
            </div>)}
        </dl> : <p className="monitor-empty">当前设备未提供可用读数。</p>}
    </section>;
}

function visibleSensors(snapshot: Snapshot): Sensor[] {
    const storage = snapshot.disks.flatMap<Sensor>(disk => {
        const metric = disk.metrics.temperature_c;
        if (!metric || typeof metric.value !== 'number') return [];
        return [{
            id: 'disk:' + disk.id, name: disk.model + ' · 磁盘 ' + disk.id,
            kind: 'temperature', value: metric.value, source: metric.source,
        }];
    });
    return [...snapshot.sensors, ...storage];
}

function Trend({ history, sensors }: { history: Snapshot[]; sensors: Sensor[] }) {
    const [choice, setChoice] = useState('');
    const sensor = sensors.find(item => item.id === choice) ?? sensors[0];
    const canvas = useRef<HTMLCanvasElement>(null);
    const points = history.map(sample => ({
        time: sample.sampled_at,
        value: visibleSensors(sample).find(item => item.id === sensor?.id)?.value,
    }));
    const values = points.flatMap(point => point.value === undefined ? [] : [point.value]);
    const min = values.length ? Math.min(...values) : 0;
    const max = values.length ? Math.max(...values) : 0;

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
            context.strokeStyle = '#dbe5ef';
            for (const ratio of [0, 0.5, 1]) {
                const y = 8 + ratio * (height - 16);
                context.beginPath();
                context.moveTo(8, y);
                context.lineTo(width - 8, y);
                context.stroke();
            }
            if (!values.length) return;
            const end = points.at(-1)?.time ?? 0;
            const start = Math.max(points[0].time, end - historySeconds);
            const ySpread = Math.max(max - min, 0.002);
            const yMin = (max + min - ySpread) / 2;
            const coordinates = (point: typeof points[number], value: number) => [
                8 + (width - 16) * ((point.time - start) / Math.max(end - start, 1)),
                height - 8 - (height - 16) * ((value - yMin) / ySpread),
            ] as const;
            context.strokeStyle = '#1460ad';
            context.fillStyle = '#1460ad';
            context.lineWidth = 2;
            context.beginPath();
            let previousTime: number | undefined;
            for (const point of points) {
                if (point.value === undefined) {
                    previousTime = undefined;
                    continue;
                }
                const xy = coordinates(point, point.value);
                if (previousTime === undefined || point.time - previousTime > intervalMs / 1000 * 2) context.moveTo(...xy);
                else context.lineTo(...xy);
                previousTime = point.time;
            }
            context.stroke();
            for (const point of points) {
                if (point.value === undefined) continue;
                const [x, y] = coordinates(point, point.value);
                context.beginPath();
                context.arc(x, y, 2, 0, 2 * Math.PI);
                context.fill();
            }
        };
        draw();
        const observer = new ResizeObserver(draw);
        observer.observe(plot);
        return () => observer.disconnect();
    }, [points, values, min, max]);

    return <section className="card monitor-panel monitor-trend">
        <div className="monitor-section-heading">
            <h3>近 10 分钟趋势</h3>
            {sensor && <label>
                <span>监测项</span>
                <select value={sensor.id} onChange={event => setChoice(event.target.value)}>
                    {sensors.map(item => <option key={item.id} value={item.id}>{item.name} · {units[item.kind]}</option>)}
                </select>
            </label>}
        </div>
        {sensor && values.length ? <>
            <p className="monitor-muted">最低 {reading(min, 3)} · 最高 {reading(max, 3)} {units[sensor.kind]} · {values.length} 次采样</p>
            <canvas ref={canvas} role="img" aria-label={sensor.name + '读数趋势，最低 ' + min + '，最高 ' + max + ' ' + units[sensor.kind]} />
        </> : <p className="monitor-empty">有传感器读数后显示趋势。</p>}
    </section>;
}

function MonitorPage({ active }: { active: boolean }) {
    const [paused, setPaused] = useState(false);
    const [resourceRefresh, setResourceRefresh] = useState(0);
    const [visible, setVisible] = useState(!document.hidden);
    const [busy, setBusy] = useState(false);
    const [error, setError] = useState('');
    const [history, setHistory] = useState<Snapshot[]>([]);
    const snapshot = history.at(-1);
    const opened = active && visible;

    const sample = useCallback(async () => {
        setBusy(true);
        try {
            const data = await requestSnapshot();
            setHistory(samples => [...samples.filter(item => item.sampled_at < data.sampled_at
                && item.sampled_at >= data.sampled_at - historySeconds), data].slice(-120));
            setError('');
        } catch (failure) {
            setError(errorMessage(failure));
        } finally {
            setBusy(false);
        }
    }, []);

    useEffect(() => {
        const onVisibility = () => setVisible(!document.hidden);
        document.addEventListener('visibilitychange', onVisibility);
        return () => document.removeEventListener('visibilitychange', onVisibility);
    }, []);

    useEffect(() => {
        if (!opened || paused) return;
        let stopped = false;
        let timer: number | undefined;
        const poll = async () => {
            await sample();
            if (!stopped) timer = window.setTimeout(poll, intervalMs);
        };
        void poll();
        return () => { stopped = true; window.clearTimeout(timer); };
    }, [opened, paused, sample]);

    const sensors = snapshot ? visibleSensors(snapshot) : [];
    const alerts = snapshot ? getAlerts(snapshot) : [];
    return <div className="monitor">
        <section className="card monitor-toolbar">
            <div>
                <h3>系统监测</h3>
                <p className="monitor-muted" role="status">
                    {busy ? '正在采集…' : paused ? '已暂停自动采样' : '硬件健康 · 每 15 秒采样'}
                    {snapshot && ' · 上次硬件采样 ' + new Date(snapshot.sampled_at * 1000).toLocaleTimeString('zh-CN')}
                </p>
            </div>
            <div className="monitor-actions">
                <button type="button" className="btn btn-secondary" onClick={() => setPaused(value => !value)}>
                    {paused ? '恢复采样' : '暂停采样'}
                </button>
                <button type="button" className="btn btn-primary" onClick={() => {
                    setResourceRefresh(value => value + 1);
                    if (!busy) void sample();
                }}>立即刷新</button>
            </div>
        </section>
        <ResourceOverview active={opened} paused={paused} refresh={resourceRefresh} />
        {error && <p className="monitor-notice" role="alert">
            采集失败。{error}{snapshot && ' 当前显示上一次成功采集的数据。'}
        </p>}
        {alerts.length > 0 && <ul className="monitor-notice" aria-label="健康预警">
            {alerts.map((alert, index) => <li key={index}>{alert}</li>)}
        </ul>}
        {snapshot && <>
            <div className="monitor-grid">
                <SensorGroup title="温度" sensors={sensors.filter(sensor => sensor.kind === 'temperature')} unit="°C" />
                <SensorGroup title="风扇转速" sensors={sensors.filter(sensor => sensor.kind === 'fan')} unit="RPM" />
                <SensorGroup title="供电电压" sensors={sensors.filter(sensor => sensor.kind === 'voltage')} unit="V" />
            </div>
            <Trend history={history} sensors={sensors} />
            <section className="card monitor-panel">
                <h3>存储健康</h3>
                {snapshot.disks.length ? <>
                    <div className="monitor-disks">{snapshot.disks.map(disk => <DiskCard key={disk.id} disk={disk} />)}</div>
                </> : <p className="monitor-empty">当前未读取到物理磁盘。</p>}
            </section>
            <details className="card monitor-panel monitor-sources">
                <summary>数据来源</summary>
                <dl>
                    {snapshot.sources.map(source => <div key={source.source}>
                        <dt>{source.source}</dt><dd>{statusLabels[source.status] ?? source.status}{source.detail && ' · ' + source.detail}</dd>
                    </div>)}
                </dl>
            </details>
        </>}
    </div>;
}

let root: ReturnType<typeof createRoot> | undefined;

export function setMonitorActive(active: boolean) {
    if (!root && active) {
        const host = document.getElementById('monitor-root');
        if (host) root = createRoot(host);
    }
    root?.render(<MonitorPage active={active} />);
}
