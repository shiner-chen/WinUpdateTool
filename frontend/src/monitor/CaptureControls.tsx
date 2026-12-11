import { useRef, useState } from 'react';
import { errorMessage } from '../shared.ts';
import { monitorCommand } from './telemetry.ts';
import type { Capture, CaptureState } from './telemetry.ts';

const durations = [1, 5, 15, 30, 60];
const captureLabels: Record<CaptureState, string> = {
    idle: '待开始', running: '录制中', writing: '正在生成报告', complete: '录制完成',
    stopped: '已手动停止', interrupted: '录制中断', export_failed: '报告导出失败',
};

function durationLabel(milliseconds = 0) {
    const total = Math.max(0, Math.floor(milliseconds / 1000));
    return `${Math.floor(total / 60).toString().padStart(2, '0')}:${(total % 60).toString().padStart(2, '0')}`;
}

export function CaptureControls({ capture, available, onChange, model, compact = false }: {
    capture?: Capture; available: boolean; onChange: () => void; model?: string; compact?: boolean;
}) {
    const [duration, setDuration] = useState(5);
    const [busy, setBusy] = useState(false);
    const [error, setError] = useState('');
    const [report, setReport] = useState('');
    const dialog = useRef<HTMLDialogElement>(null);
    const state = capture?.state ?? 'idle';
    const running = state === 'running';
    const writing = state === 'writing';
    const id = capture?.id;
    const canExport = id && !running && !writing && (capture?.sample_count ?? 0) > 0;
    const formats = capture?.formats ?? [];
    const reportUrl = (format: string) => `/api/v1/monitor/report/${encodeURIComponent(id ?? '')}?format=${encodeURIComponent(format)}`;

    async function perform(operation: () => Promise<unknown>) {
        if (busy) return;
        setBusy(true);
        setError('');
        try { await operation(); }
        catch (failure) { setError(errorMessage(failure)); }
        finally { setBusy(false); }
    }

    function run(action: string, args?: object) {
        return perform(async () => { await monitorCommand(action, args); onChange(); });
    }

    function openReport() {
        return perform(async () => {
            const response = await fetch(reportUrl('html'), { cache: 'no-store' });
            if (!response.ok) throw new Error('无法打开本次录制报告。');
            setReport(await response.text());
            dialog.current?.showModal();
        });
    }

    return <section className={compact ? 'monitor-overlay-capture' : 'monitor-control card'} aria-label="定时录制">
        {!compact && <h3>定时录制</h3>}
        <div className="monitor-control-row">
            <label className="monitor-field">时长
                <select value={duration} onChange={event => setDuration(Number(event.target.value))}
                    disabled={!available || running || writing || busy}>
                    {durations.map(minutes => <option key={minutes} value={minutes}>{minutes} 分钟</option>)}
                </select>
            </label>
            <button type="button" className={`btn ${running ? 'btn-secondary' : 'btn-primary'}`} disabled={!available || writing || busy}
                onClick={() => void (running ? run('capture.stop') : run('capture.start', { duration_minutes: duration, model }))}>
                {running ? '停止录制' : '开始录制'}
            </button>
        </div>
        <p className="monitor-control-status" role="status">
            {available ? captureLabels[state] : '等待采集服务'}
            {running && ` · 已录 ${durationLabel(capture?.elapsed_ms)} · 剩余 ${durationLabel(capture?.remaining_ms)}`}
            {!compact && (capture?.sample_count ?? 0) > 0 && ` · ${capture?.valid_sample_count ?? 0}/${capture?.sample_count} 次有效采样`}
        </p>
        {running && !compact && <progress aria-label="录制进度" max={capture?.duration_ms || 1} value={capture?.elapsed_ms ?? 0} />}
        {!compact && <>
            <div className="monitor-control-row monitor-report-actions">
                {formats.includes('html') && <button className="monitor-link" type="button" disabled={busy} onClick={() => void openReport()}>查看报告</button>}
                {formats.includes('csv') && <a href={reportUrl('csv')} download>采样 CSV</a>}
                {formats.includes('frames.csv') && <a href={reportUrl('frames.csv')} download>逐帧 CSV</a>}
                {canExport && <button className="monitor-link" type="button" disabled={busy}
                    onClick={() => void run('capture.export', { id })}>重新导出</button>}
                {id && !running && !writing && window.__TAURI__?.core && <button className="monitor-link" type="button" disabled={busy}
                    onClick={() => void perform(() => window.__TAURI__!.core!.invoke('open_monitor_report_directory', {}))}>打开目录</button>}
            </div>
            <dialog className="monitor-report" ref={dialog} onClose={() => setReport('')}>
                <header><h3>录制报告</h3><button className="btn btn-secondary" type="button" onClick={() => dialog.current?.close()}>关闭</button></header>
                {report && <iframe title="系统监测录制报告" sandbox="allow-scripts" srcDoc={report} />}
            </dialog>
        </>}
        {(error || capture?.error) && <p className="monitor-controls-error" role="alert">{error || capture?.error}</p>}
    </section>;
}
