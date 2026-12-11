import { useEffect, useState } from 'react';
import { errorMessage } from '../shared.ts';
import { formatReading, monitorCommand } from './telemetry.ts';
import type { FpsState } from './telemetry.ts';

type Target = { pid: number; name: string };
const statusLabels: Record<string, string> = {
    disabled: '跟踪已关闭', unavailable: 'PresentMon 插件不可用', waiting: '等待目标应用的帧数据',
    read: '正在跟踪', denied: '采集帧数据所需的权限不足', failed: '帧数据采集失败',
};

export function FpsControls({ fps, available, onChange }: { fps?: FpsState; available: boolean; onChange: () => void }) {
    const [mode, setMode] = useState<FpsState['mode']>('foreground');
    const [pid, setPid] = useState<number>();
    const [targets, setTargets] = useState<Target[]>([]);
    const [loadingTargets, setLoadingTargets] = useState(false);
    const [busy, setBusy] = useState(false);
    const [error, setError] = useState('');
    const enabled = fps?.enabled ?? false;

    useEffect(() => {
        if (!fps?.enabled) return;
        setMode(fps.mode);
        if (fps.mode === 'manual' && fps.target_pid != null) setPid(fps.target_pid);
    }, [fps?.enabled, fps?.mode, fps?.target_pid]);

    async function loadTargets() {
        setError('');
        setLoadingTargets(true);
        try { setTargets(await monitorCommand<Target[]>('fps.targets')); }
        catch (failure) { setError(errorMessage(failure)); }
        finally { setLoadingTargets(false); }
    }

    async function configure(nextEnabled: boolean, nextMode: FpsState['mode'], nextPid?: number) {
        setBusy(true);
        setError('');
        try {
            await monitorCommand('fps.configure', { enabled: nextEnabled, mode: nextMode, target_pid: nextMode === 'manual' ? nextPid : undefined });
            onChange();
        } catch (failure) { setError(errorMessage(failure)); }
        finally { setBusy(false); }
    }

    function changeMode(next: FpsState['mode']) {
        setMode(next);
        if (next === 'manual') void loadTargets();
        else if (enabled) void configure(true, next);
    }

    return <section className="monitor-control card" aria-label="FPS 跟踪">
        <h3>FPS 跟踪</h3>
        <div className="monitor-control-row">
            <button className="btn btn-secondary" type="button" disabled={!available || busy || (!enabled && fps?.available !== true)
                || (!enabled && mode === 'manual' && pid == null)} onClick={() => void configure(!enabled, mode, pid)}>
                {enabled ? '停止跟踪' : '启用 FPS'}
            </button>
            <div className="monitor-segments" role="group" aria-label="FPS 目标模式">
                <button type="button" aria-pressed={mode === 'foreground'} disabled={!available || busy} onClick={() => changeMode('foreground')}>自动前台</button>
                <button type="button" aria-pressed={mode === 'manual'} disabled={!available || busy} onClick={() => changeMode('manual')}>手动</button>
            </div>
        </div>
        {mode === 'manual' && <div className="monitor-control-row monitor-fps-target">
            <label className="monitor-field">目标进程
                <select value={pid ?? ''} disabled={!available || busy || loadingTargets} onChange={event => {
                    const value = Number(event.target.value) || undefined;
                    setPid(value);
                    if (enabled && value !== undefined) void configure(true, 'manual', value);
                }}>
                    <option value="" disabled>{loadingTargets ? '正在读取…' : '选择进程'}</option>
                    {pid != null && !targets.some(target => target.pid === pid) && <option value={pid}>{fps?.target_name || 'PID'} {pid}</option>}
                    {targets.map(target => <option key={target.pid} value={target.pid}>{target.name} · {target.pid}</option>)}
                </select>
            </label>
            <button type="button" className="monitor-link" disabled={!available || busy || loadingTargets} onClick={() => void loadTargets()}>刷新进程</button>
        </div>}
        <p className="monitor-control-status" role="status">{available ? statusLabels[fps?.status ?? 'unavailable'] ?? fps?.status : '等待采集服务'}
            {enabled && fps?.target_name && ` · ${fps.target_name}`}
        </p>
        {enabled && <dl className="monitor-fps-readings">
            <div><dt>当前 FPS</dt><dd>{formatReading(fps?.fps)}</dd></div>
            <div><dt>1% low</dt><dd>{formatReading(fps?.low_1pct)}</dd></div>
            <div><dt>0.1% low</dt><dd>{formatReading(fps?.low_0_1pct)}</dd></div>
        </dl>}
        {(error || fps?.error) && <p className="monitor-controls-error" role="alert">{error || fps?.error}</p>}
    </section>;
}
