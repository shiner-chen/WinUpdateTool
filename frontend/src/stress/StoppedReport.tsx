import { useEffect, useRef, useState } from 'react';
import { errorMessage } from '../shared.ts';
import type { StressRun } from './api.ts';
import { describe, states, workloads } from './labels.ts';
import { duration } from './RunCharts.tsx';

export function StoppedReport({ run, onClose, onExport, onOpenDirectory }: {
    run: StressRun; onClose: () => void; onExport: (format: string) => Promise<void>; onOpenDirectory: () => Promise<void>;
}) {
    const dialog = useRef<HTMLDialogElement>(null);
    const [chooseFormat, setChooseFormat] = useState(false);
    const [format, setFormat] = useState('html');
    const [exporting, setExporting] = useState(false);
    const [error, setError] = useState('');
    const passed = run.phases.filter(phase => phase.state === 'passed').length;
    const failed = run.phases.filter(phase => phase.state === 'failed').length;
    const unfinished = run.phases.filter(phase => phase.state === 'interrupted' || phase.state === 'skipped').length;
    const inconclusive = run.phases.length - passed - failed - unfinished;

    useEffect(() => {
        const modal = dialog.current;
        modal?.showModal();
        return () => { if (modal?.open) modal.close(); };
    }, []);

    async function exportReport() {
        setExporting(true);
        setError('');
        try {
            await onExport(format);
            onClose();
        } catch (failure) { setError(errorMessage(failure)); }
        finally { setExporting(false); }
    }

    async function openDirectory() {
        setError('');
        try { await onOpenDirectory(); }
        catch (failure) { setError(errorMessage(failure)); }
    }

    return <dialog ref={dialog} className="stress-stopped" aria-labelledby="stress-stopped-title"
        onCancel={event => { event.preventDefault(); if (!exporting) onClose(); }}>
        <header>
            <p>运行用时 {duration(run.elapsed_seconds)}</p>
            <h2 id="stress-stopped-title"><span aria-hidden="true">×</span>测试已停止</h2>
            <p>{passed} 项通过 · {failed} 项失败 · {unfinished} 项未完成{inconclusive > 0 && ` · ${inconclusive} 项未判定通过` }</p>
        </header>
        <ul aria-label="阶段结果">{run.phases.map(phase => <li key={phase.phase_id}>
            <strong>{run.configuration.cycles > 1 ? `第 ${phase.cycle} 轮 · ` : ''}{workloads[phase.test][0]}</strong>
            <span>{phase.reason === 'stopped' ? '完成前停止' : describe(phase.reason)}</span>
            <b data-state={phase.state}>{states[phase.state] ?? phase.state}</b>
        </li>)}</ul>
        <footer>
            <p>本次已保存运行记录。可现在导出报告，或之后从运行历史导出。</p>
            {error && <p role="alert">{error}</p>}
            <div className="stress-actions">
                <button type="button" className="btn btn-secondary" autoFocus disabled={exporting} onClick={onClose}>关闭</button>
                <button type="button" className="btn btn-secondary" disabled={exporting} onClick={() => void openDirectory()}>打开目录</button>
                {chooseFormat ? <label>报告格式 <select value={format} disabled={exporting} onChange={event => setFormat(event.target.value)}>
                    <option value="html">HTML</option><option value="txt">TXT</option><option value="json">JSON</option>
                </select></label> : <button type="button" className="btn btn-secondary" disabled={exporting}
                    onClick={() => setChooseFormat(true)}>选择格式…</button>}
                <button type="button" className="btn btn-primary" disabled={exporting} onClick={() => void exportReport()}>
                    {exporting ? '正在导出…' : `导出 ${format.toUpperCase()} 报告`}
                </button>
            </div>
        </footer>
    </dialog>;
}
