import { useEffect, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { errorMessage } from '../shared.ts';
import { CaptureControls } from './CaptureControls.tsx';
import { formatReading, monitorCommand, readingFor, readingForDisplay, usePageVisible, useTelemetry } from './telemetry.ts';
import type { FpsState, Telemetry } from './telemetry.ts';
import './monitor.css';

type Size = 'small' | 'medium' | 'large';
type Corner = 'top_left' | 'top_right' | 'bottom_left' | 'bottom_right';
type Preferences = { size: Size; corner: Corner; metrics: string[]; always_on_top: boolean };
const sizes: [Size, string][] = [['small', '小'], ['medium', '中'], ['large', '大']];
const corners: [Corner, string][] = [['top_left', '左上角'], ['top_right', '右上角'], ['bottom_left', '左下角'], ['bottom_right', '右下角']];
const initial: Preferences = { size: 'medium', corner: 'top_right', always_on_top: true,
    metrics: ['cpu_usage', 'cpu_temperature', 'gpu_usage', 'gpu_temperature', 'memory_usage', 'memory_used', 'gpu_memory_usage', 'gpu_memory_used'] };
const channelName = 'monitor-overlay-preferences';

const overlayMetrics: { title: string; label?: string; metrics: string[]; group: 'cpu' | 'gpu' | 'disk' | 'system' | 'fps'; unit?: string }[] = [
    { title: 'CPU 利用率与温度', label: 'CPU', metrics: ['cpu_usage', 'cpu_temperature'], group: 'cpu' },
    { title: 'CPU 功耗', metrics: ['cpu_power'], group: 'cpu' },
    { title: 'CPU 频率', metrics: ['cpu_frequency'], group: 'cpu' },
    { title: 'GPU 利用率与温度', label: 'GPU', metrics: ['gpu_usage', 'gpu_temperature'], group: 'gpu' },
    { title: 'GPU 功耗', metrics: ['gpu_power'], group: 'gpu' },
    { title: 'GPU 频率', metrics: ['gpu_frequency'], group: 'gpu' },
    { title: 'GPU 热点', metrics: ['gpu_hotspot'], group: 'gpu' },
    { title: '显存结温', metrics: ['gpu_memory_temperature'], group: 'gpu' },
    { title: '内存用量', label: '内存', metrics: ['memory_usage', 'memory_used'], group: 'system' },
    { title: '显存用量', label: '显存', metrics: ['gpu_memory_usage', 'gpu_memory_used'], group: 'gpu' },
    { title: 'VRM 温度', metrics: ['vrm_temperature'], group: 'cpu' },
    { title: '磁盘温度', metrics: ['disk_temperature'], group: 'disk' },
    { title: 'CPU 风扇', metrics: ['cpu_fan'], group: 'cpu' },
    { title: 'GPU 风扇', metrics: ['gpu_fan'], group: 'gpu' },
    { title: '当前 FPS', metrics: ['fps'], group: 'fps' },
    { title: 'FPS 1% low', metrics: ['low_1pct'], group: 'fps' },
    { title: 'FPS 0.1% low', metrics: ['low_0_1pct'], group: 'fps' },
    { title: '动画误差', metrics: ['animation_error_ms'], group: 'fps', unit: 'ms' },
    { title: 'GPU 忙碌时间', metrics: ['gpu_busy_ms'], group: 'fps', unit: 'ms' },
    { title: '显示延迟', metrics: ['display_latency_ms'], group: 'fps', unit: 'ms' },
    { title: '生成帧数', metrics: ['generated_frames'], group: 'fps' },
];

function setWindow(visible: boolean, preferences: Preferences) {
    return window.__TAURI__?.core?.invoke('set_monitor_overlay', {
        visible, size: preferences.size, corner: preferences.corner.replace('_', '-'), alwaysOnTop: preferences.always_on_top,
    });
}

export function useOverlayPreferences(active: boolean) {
    const [prefs, setPrefs] = useState(initial);
    useEffect(() => {
        if (!active) return;
        let activeRequest = true;
        const load = () => void monitorCommand<Preferences>('overlay.preferences.get').then(next => {
            if (activeRequest) setPrefs(next);
        }).catch(() => {});
        load();
        const channel = new BroadcastChannel(channelName);
        channel.onmessage = event => setPrefs(event.data as Preferences);
        return () => { activeRequest = false; channel.close(); };
    }, [active]);
    return { prefs, setPrefs };
}

export function useOverlayControls(active: boolean, available: boolean) {
    const { prefs, setPrefs } = useOverlayPreferences(active && available);
    const [show, setShow] = useState(false);
    const [busy, setBusy] = useState(false);
    const [error, setError] = useState('');
    const desktop = !!window.__TAURI__?.core;
    useEffect(() => {
        if (!active || !desktop) return;
        let mounted = true;
        const check = () => void window.__TAURI__!.core!.invoke<boolean>('monitor_overlay_visible', {}).then(visible => {
            if (mounted) setShow(visible);
        }).catch(() => {});
        check();
        const timer = window.setInterval(check, 1000);
        return () => { mounted = false; window.clearInterval(timer); };
    }, [active, desktop]);

    async function update(next: Preferences, nextVisible = show, persist = true) {
        if (busy) return;
        setBusy(true);
        setError('');
        try {
            if (persist) {
                const stored = await monitorCommand<Preferences>('overlay.preferences.set', next);
                setPrefs(stored);
                const channel = new BroadcastChannel(channelName);
                channel.postMessage(stored);
                channel.close();
            }
            if (desktop && (show || nextVisible)) await setWindow(nextVisible, next);
            setShow(nextVisible);
        } catch (failure) { setError(errorMessage(failure)); }
        finally { setBusy(false); }
    }

    const control = <section className="monitor-control card" aria-label="悬浮窗">
            <h3>悬浮窗</h3>
            <div className="monitor-control-row">
                <button className="btn btn-secondary" type="button" disabled={!desktop || !available || busy}
                    onClick={() => void update(prefs, !show, false)}>{show ? '关闭悬浮窗' : '显示悬浮窗'}</button>
                <div className="monitor-segments" role="group" aria-label="悬浮窗大小">
                    {sizes.map(([size, title]) => <button key={size} type="button" aria-pressed={prefs.size === size}
                        disabled={!desktop || !available || busy} onClick={() => void update({ ...prefs, size })}>{title}</button>)}
                </div>
                <select value={prefs.corner} aria-label="悬浮窗位置" disabled={!desktop || !available || busy}
                    onChange={event => void update({ ...prefs, corner: event.target.value as Corner })}>
                    {corners.map(([corner, title]) => <option key={corner} value={corner}>{title}</option>)}
                </select>
            </div>
            {desktop ? <label className="monitor-check monitor-pin"><input type="checkbox" checked={prefs.always_on_top}
                disabled={!available || busy} onChange={event => void update({ ...prefs, always_on_top: event.target.checked })} />置顶</label>
                : <p className="monitor-control-status">悬浮窗需要桌面版。</p>}
            {error && <p className="monitor-controls-error" role="alert">{error}</p>}
        </section>;
    const settings = <details className="card monitor-panel monitor-overlay-settings">
            <summary>悬浮窗指标</summary>
            <div className="monitor-overlay-options">
                {overlayMetrics.map(({ title, metrics, group }) => {
                    const checked = metrics.some(metric => prefs.metrics.includes(metric));
                    return <label key={title} className="monitor-check">
                        <input type="checkbox" checked={checked} disabled={!desktop || !available || busy}
                            onChange={() => void update({ ...prefs, metrics: checked
                                ? prefs.metrics.filter(metric => !metrics.includes(metric))
                                : [...new Set([...prefs.metrics, ...metrics])] })} />
                        <span>{title}{group === 'fps' && !title.includes('FPS') && <small> · FPS</small>}</span>
                    </label>;
                })}
            </div>
        </details>;
    return { control, settings };
}

type FpsMetric = 'fps' | 'low_1pct' | 'low_0_1pct' | 'animation_error_ms' | 'gpu_busy_ms' | 'display_latency_ms' | 'generated_frames';
function metricRows(snapshot: Telemetry | undefined, preferences: Preferences, online: boolean) {
    const devices = {
        cpu: snapshot?.devices.find(device => device.kind === 'cpu')?.id ?? 'cpu',
        gpu: snapshot?.devices.find(device => device.kind === 'gpu')?.id,
        disk: (snapshot?.devices.find(device => device.kind === 'disk' && device.system)
            ?? snapshot?.devices.find(device => device.kind === 'disk'))?.id,
        system: 'system',
    };
    return overlayMetrics.flatMap(({ title, label, metrics, group, unit }) => {
        const selected = metrics.filter(metric => preferences.metrics.includes(metric));
        if (!selected.length) return [];
        const values = selected.map(metric => {
            if (group === 'fps') {
                const fps: FpsState | undefined = snapshot?.fps;
                return formatReading(online && fps?.status === 'read' ? fps[metric as FpsMetric] : null, unit);
            }
            const reading = readingForDisplay(readingFor(snapshot, metric, devices[group]), online ? snapshot?.sampled_at_ms : Date.now());
            const number = reading?.status === 'read' || reading?.status === 'stale' ? reading.value : null;
            const value = reading?.unit === 'B' && number != null
                ? formatReading(number / 1048576, 'MiB') : formatReading(number, reading?.unit);
            return reading?.status === 'stale' && value !== '—' ? value + '（旧）' : value;
        });
        return [{ title: label ?? title, value: values.join(' · ') }];
    });
}

function MonitorOverlay() {
    const visible = usePageVisible();
    const { snapshot, error, reload } = useTelemetry(visible, false, 'live', 'overlay');
    const { prefs } = useOverlayPreferences(visible && Boolean(snapshot));
    const online = !!snapshot && !error;
    const rows = metricRows(snapshot, prefs, online);
    return <main className={`monitor-overlay monitor-overlay-${prefs.size}`}>
        <header><h1>系统监测</h1><span>{error ? '连接中断' : online ? '实时' : '连接中'}</span></header>
        {rows.length > 0 && <dl>{rows.map(({ title, value }) => <div key={title}><dt>{title}</dt><dd>{value}</dd></div>)}</dl>}
        <CaptureControls capture={snapshot?.capture} available={online} onChange={reload} compact />
    </main>;
}

export function mountMonitorOverlay(host: HTMLElement) {
    createRoot(host).render(<MonitorOverlay />);
}
