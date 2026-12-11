import { useEffect, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { errorMessage, queryStatus } from '../shared.ts';
import { CaptureControls } from './CaptureControls.tsx';
import { FpsControls } from './FpsControls.tsx';
import { LiveMetrics } from './LiveMetrics.tsx';
import { useLegacyResources } from './useLegacyResources.ts';
import { useOverlayControls } from './MonitorOverlay.tsx';
import { formatReading, monitorCommand, readingFor, readingForDisplay, sampleTime, usePageVisible, useTelemetry } from './telemetry.ts';
import type { Device, Telemetry, ViewWindow } from './telemetry.ts';
import type { Machine, Overview } from '../diagnostic/types.ts';
import './monitor.css';

function chooseDevice(devices: Device[], id: string, kind: string) {
    const candidates = devices.filter(device => device.kind === kind);
    return candidates.find(device => device.id === id) ?? candidates.find(device => device.system) ?? candidates[0];
}

function summarize(snapshot: Telemetry | undefined, metric: string, device?: string, unit?: string) {
    const reading = readingForDisplay(readingFor(snapshot, metric, device), snapshot?.sampled_at_ms);
    return formatReading(reading?.status === 'read' ? reading.value : null, unit ?? reading?.unit);
}

export function MonitorHeader({ title = '系统监测', machine, snapshot, gpu, disk }: {
    title?: string; machine?: Machine; snapshot?: Telemetry; gpu?: Device; disk?: Device;
}) {
    const cpu = snapshot?.devices.find(device => device.kind === 'cpu');
    const summary = snapshot?.summary;
    const cpuName = summary?.cpu ?? machine?.cpu ?? (cpu?.name !== 'CPU' ? cpu?.name : undefined);
    const memoryBytes = summary?.memory_bytes ?? machine?.memory_bytes ?? snapshot?.resources?.memory?.total_bytes;
    const cores = cpu?.physical_cores && cpu?.logical_cores ? `${cpu.physical_cores} 核 / ${cpu.logical_cores} 线程` : (snapshot?.cpu_threads ? `${snapshot.cpu_threads} 线程` : '');
    const overview = [summary?.model ?? machine?.model, cpuName, cores, memoryBytes && `${formatReading(memoryBytes / 2 ** 30)} GB 内存`,
        gpu?.name, summary?.windows ?? (machine?.windows && machine?.build ? `${machine.windows} (${machine.build})` : machine?.windows)].filter(Boolean);
    const adapters = summary?.network_adapters ?? snapshot?.network_adapters ?? [];
    return <header className="monitor-header">
        <h2>{title}</h2>
        <p>{overview.length ? overview.join(' · ') : '正在读取设备概要…'}</p>
        <div className="monitor-header-status">
            <ul className="monitor-interfaces" aria-label="网卡与链路速率">
                {adapters.map(adapter => <li key={adapter.id}>{adapter.name} <strong>
                    {adapter.link_speed_bps && adapter.link_speed_bps >= 1e9 ? formatReading(adapter.link_speed_bps / 1e9, 'Gb/s')
                        : formatReading(adapter.link_speed_bps == null ? null : adapter.link_speed_bps / 1e6, 'Mb/s')}
                </strong></li>)}
            </ul>
            <dl className="monitor-chips">
                <div><dt>CPU</dt><dd>{summarize(snapshot, 'cpu_temperature', cpu?.id, '°C')}<span>·</span>
                    {summarize(snapshot, 'cpu_usage', cpu?.id, '%')}<span>·</span>{summarize(snapshot, 'cpu_frequency', cpu?.id, 'MHz')}</dd></div>
                <div><dt>GPU</dt><dd>{summarize(snapshot, 'gpu_temperature', gpu?.id, '°C')}<span>·</span>{summarize(snapshot, 'gpu_usage', gpu?.id, '%')}</dd></div>
                <div><dt>磁盘</dt><dd>{summarize(snapshot, 'disk_temperature', disk?.id, '°C')}</dd></div>
            </dl>
        </div>
    </header>;
}

function MonitorPage({ active }: { active: boolean }) {
    const [paused, setPaused] = useState(false);
    const [resourceRefresh, setResourceRefresh] = useState(0);
    const [refreshError, setRefreshError] = useState('');
    const [machine, setMachine] = useState<Machine>();
    const [windowType, setWindowType] = useState<ViewWindow>('live');
    const [gpuChoice, setGpuChoice] = useState('');
    const [diskChoice, setDiskChoice] = useState('');
    const opened = usePageVisible() && active;
    const live = useTelemetry(opened, paused, windowType, 'page');
    const { snapshot, chartSnapshot } = live;
    const online = !!snapshot && !live.error;
    const fallback = live.loaded && !snapshot;
    const overlay = useOverlayControls(opened, online);
    const legacy = useLegacyResources(opened && fallback, paused, resourceRefresh);
    const devices = snapshot?.devices ?? [];
    const gpu = chooseDevice(devices, gpuChoice, 'gpu');
    const disk = chooseDevice(devices, diskChoice, 'disk');

    useEffect(() => {
        if (!opened || machine) return;
        let mounted = true;
        void queryStatus<Overview>('diagnostic/overview').then(({ data }) => {
            if (mounted) setMachine(data.machine);
        }).catch(() => {});
        return () => { mounted = false; };
    }, [opened, machine]);

    async function refresh() {
        setRefreshError('');
        setResourceRefresh(previous => previous + 1);
        if (fallback) return;
        try { await monitorCommand('refresh'); }
        catch (error) { if (!fallback) setRefreshError(errorMessage(error)); }
        live.refresh();
    }

    const shownChart = windowType === 'capture' && chartSnapshot?.capture?.id !== snapshot?.capture?.id ? undefined : chartSnapshot ?? legacy.snapshot;
    return <div className="monitor monitor-dashboard">
        <MonitorHeader machine={machine} snapshot={paused ? shownChart : snapshot ?? legacy.snapshot} gpu={gpu} disk={disk} />
        <div className="monitor-control-grid">
            <CaptureControls capture={snapshot?.capture} available={online} onChange={live.reload} model={snapshot?.summary?.model ?? machine?.model} />
            {overlay.control}
            <FpsControls fps={snapshot?.fps} available={online} onChange={live.reload} />
        </div>
        {live.error && <p className="monitor-notice" role="alert">{live.error}{fallback ? ' · 已切换到兼容监测。' : ' · 显示上次读取结果。'}</p>}
        {fallback && legacy.error && <p className="monitor-notice" role="alert">{legacy.error}</p>}
        <section className="monitor-live" aria-labelledby="monitor-live-heading">
            <div className="monitor-section-heading monitor-live-heading">
                <div>
                    <h3 id="monitor-live-heading">实时指标</h3>
                    <p className="monitor-muted" role="status">{paused ? '显示已暂停' : online ? '持续采样' : legacy.snapshot ? '兼容采样' : '等待实时采样'}
                        {shownChart?.sampled_at_ms ? ' · 最新采样 ' + sampleTime(shownChart.sampled_at_ms) : ''}</p>
                </div>
                <div className="monitor-control-row">
                    <div className="monitor-segments" role="group" aria-label="时间窗口">
                        <button type="button" aria-pressed={windowType === 'live'} onClick={() => setWindowType('live')}>最近 2 分钟</button>
                        <button type="button" aria-pressed={windowType === 'capture'} disabled={!snapshot?.capture?.id}
                            onClick={() => setWindowType('capture')}>录制窗口</button>
                    </div>
                    <button type="button" className="btn btn-secondary" onClick={() => setPaused(previous => !previous)}>
                        {paused ? '恢复显示' : '暂停显示'}
                    </button>
                    <button type="button" className="btn btn-secondary" onClick={() => void refresh()}>立即刷新</button>
                </div>
            </div>
            {refreshError && <p className="monitor-controls-error" role="alert">{refreshError}</p>}
            {(gpu || disk) && <div className="monitor-control-row monitor-device-picker">
                {gpu && <label className="monitor-field">GPU
                    <select value={gpu.id} onChange={event => setGpuChoice(event.target.value)}>
                        {devices.filter(device => device.kind === 'gpu').map(device => <option key={device.id} value={device.id}>{device.name}</option>)}
                    </select>
                </label>}
                {disk && <label className="monitor-field">磁盘
                    <select value={disk.id} onChange={event => setDiskChoice(event.target.value)}>
                        {devices.filter(device => device.kind === 'disk').map(device => <option key={device.id} value={device.id}>{device.name}</option>)}
                    </select>
                </label>}
            </div>}
            <LiveMetrics key={windowType} snapshot={shownChart} windowType={windowType} gpu={gpu?.id} disk={disk?.id} machine={machine}
                loading={!live.loaded || (online && !shownChart)} online={online || (!!legacy.snapshot && !legacy.error)} />
        </section>
        {overlay.settings}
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
