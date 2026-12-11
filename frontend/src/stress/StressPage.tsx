import { useEffect, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { confirmOperation, errorMessage } from '../shared.ts';
import { MonitorHeader } from '../monitor/MonitorPage.tsx';
import { RunView } from './RunView.tsx';
import { StoppedReport } from './StoppedReport.tsx';
import { describe, rendererNames, states, workloads } from './labels.ts';
import { usePageVisible, useTelemetry } from '../monitor/telemetry.ts';
import { defaultTransient, estimateMinutes, gpuRenderers, presetConfig, presetFor, presets, tests } from './config.ts';
import type { StressConfig, TestId, TransientConfig } from './config.ts';
import { stressRequest } from './api.ts';
import type { Capability, StressPlan, StressRun } from './api.ts';
import './stress.css';

const captions = {
    quick: ['快速检查', 'CPU、内存、GPU · 每项 5 分钟'],
    standard: ['标准老化', '六项测试 · 每项 15 分钟'],
    overnight: ['通宵老化', '八项测试 · 每项 60 分钟'],
    custom: ['自定义', '设置测试项目、时长和轮数'],
};
function StressPage({ active }: { active: boolean }) {
    const opened = usePageVisible() && active;
    const [config, setConfig] = useState(() => presetConfig('standard'));
    const [custom, setCustom] = useState(false);
    const [capabilities, setCapabilities] = useState<Record<TestId, Capability>>();
    const [history, setHistory] = useState<StressRun[]>([]);
    const [historyId, setHistoryId] = useState('');
    const [detailId, setDetailId] = useState('');
    const [stoppedRunId, setStoppedRunId] = useState('');
    const [run, setRun] = useState<StressRun | null>(null);
    const [busy, setBusy] = useState(false);
    const [error, setError] = useState('');
    const [exportedPath, setExportedPath] = useState('');
    const [connectionError, setConnectionError] = useState('');
    const [capabilityError, setCapabilityError] = useState('');
    const [historyError, setHistoryError] = useState('');
    const live = useTelemetry(opened, false, 'live', 'stress');
    const snapshot = live.snapshot;
    const gpu = snapshot?.devices.find(device => device.kind === 'gpu');
    const disk = snapshot?.devices.find(device => device.kind === 'disk' && device.system) ?? snapshot?.devices.find(device => device.kind === 'disk');
    const running = !!run && !run.finished_at;
    const selected = custom ? 'custom' : presetFor(config);
    const transient = config.transient ?? defaultTransient;
    const idleSeconds = transient.period_s + (transient.duty === 'asymmetric' ? 2 : 0);

    useEffect(() => {
        if (!opened) return;
        const controller = new AbortController();
        let nextCapabilityCheck = 0;
        let timer = 0;
        async function poll() {
            try {
                const current = await stressRequest<StressRun | null>('current', undefined, controller.signal);
                if (controller.signal.aborted) return;
                if (current && !current.finished_at) setDetailId(current.run_id);
                setRun(current);
                setConnectionError('');
                if (Date.now() >= nextCapabilityCheck && (!current || current.finished_at)) {
                    try {
                        const result = await stressRequest<Record<TestId, Capability>>('capabilities', undefined, controller.signal);
                        if (controller.signal.aborted) return;
                        setCapabilities(result);
                        setCapabilityError('');
                        const timedOut = Object.values(result).some(item => item.reason === 'gpu_probe_timeout');
                        nextCapabilityCheck = timedOut ? Date.now() + 5000 : Infinity;
                    } catch (error) {
                        if (controller.signal.aborted) return;
                        setCapabilityError(errorMessage(error));
                        nextCapabilityCheck = Date.now() + 5000;
                    }
                }
            } catch (error) {
                if (controller.signal.aborted) return;
                setConnectionError(errorMessage(error));
                nextCapabilityCheck = 0;
            } finally {
                if (!controller.signal.aborted) timer = window.setTimeout(() => void poll(), 1000);
            }
        }
        void poll();
        return () => { controller.abort(); window.clearTimeout(timer); };
    }, [opened]);

    const shownRun = running ? run : history.find(item => item.run_id === historyId) ?? run;
    const finishedRunId = run?.finished_at ? run.run_id : undefined;
    const historyReady = opened && !!capabilities && !connectionError;
    useEffect(() => {
        if (!historyReady) return;
        const controller = new AbortController();
        void stressRequest<StressRun[]>('history', undefined, controller.signal).then(result => {
            if (controller.signal.aborted) return;
            setHistory(result);
            setHistoryError('');
        }).catch(error => { if (!controller.signal.aborted) setHistoryError(errorMessage(error)); });
        return () => controller.abort();
    }, [historyReady, finishedRunId]);

    async function exportRun(runId: string, format: string) {
        setExportedPath('');
        const result = await stressRequest<{ path: string }>('export', { run_id: runId, format });
        setExportedPath(result.path);
    }

    async function openReportDirectory() {
        await stressRequest('open-report-directory', {});
    }

    async function start() {
        setExportedPath('');
        setBusy(true);
        setError('');
        try {
            const plan = await stressRequest<StressPlan>('preview', config);
            const executable = plan.phases.filter(phase => phase.capability.available);
            if (!executable.length) throw new Error('所选项目均不可用。' + plan.unavailable.map(phase =>
                `${workloads[phase.test][0]}：${describe(phase.capability.reason)}`).filter((item, i, all) => all.indexOf(item) === i).join('，'));
            const lines = plan.phases.map(phase => {
                const title = `第 ${phase.cycle} 轮 · ${workloads[phase.test][0]}`;
                return phase.capability.available ? `${title}${phase.capability.device_name ? ` · ${phase.capability.device_name}` : ''}`
                    : `${title} · 跳过（${describe(phase.capability.reason)}）`;
            });
            if (await confirmOperation(`预计运行 ${executable.length * config.duration_min} 分钟。确认开始？\n\n${lines.join('\n')}`)) {
                const started = await stressRequest<StressRun>('start', { plan_id: plan.plan_id, accept_unavailable: plan.unavailable.length > 0 });
                setDetailId(started.run_id);
                setRun(started);
            }
        } catch (error) { setError(errorMessage(error)); }
        finally { setBusy(false); }
    }

    async function command(action: 'skip' | 'stop') {
        if (!run) return;
        setBusy(true);
        setError('');
        try {
            if (action === 'skip') {
                await stressRequest('skip', { run_id: run.run_id, phase_id: run.current_phase_id });
            } else {
                setStoppedRunId(run.run_id);
                await stressRequest('stop', { run_id: run.run_id, defer_auto_export: true });
            }
        } catch (error) { setError(errorMessage(error)); }
        finally { setBusy(false); }
    }

    async function refreshHistory() {
        try {
            setHistory(await stressRequest<StressRun[]>('history'));
            setHistoryError('');
        } catch (error) { setHistoryError(errorMessage(error)); }
    }

    function updateGpu(settings: Partial<StressConfig['gpu']>) {
        setCustom(true);
        setConfig(previous => ({ ...previous, gpu: { ...previous.gpu, ...settings } }));
    }

    function updateTransient(settings: Partial<TransientConfig>) {
        setCustom(true);
        setConfig(previous => ({ ...previous, transient: { ...(previous.transient ?? defaultTransient), ...settings } }));
    }

    function toggle(test: TestId) {
        setConfig(previous => ({ ...previous, tests: tests.filter(id => id === test ? !previous.tests.includes(id) : previous.tests.includes(id)) }));
    }

    const detail = running || run?.run_id === detailId ? run : history.find(item => item.run_id === detailId);
    return <div className="stress monitor">
        <MonitorHeader title="压力测试" snapshot={snapshot} gpu={gpu} disk={disk} />
        {exportedPath && <p className="monitor-notice stress-export-path" role="status">报告已保存到 <strong>{exportedPath}</strong></p>}
        {error && <p className="monitor-notice" role="alert">{error}</p>}
        {connectionError && connectionError !== error && <p className="monitor-notice" role="alert">{connectionError}</p>}
        {opened && run?.run_id === stoppedRunId && run.finished_at && run.reason === 'stopped' && run.report_export_deferred &&
            <StoppedReport key={`report-${run.run_id}`} run={run} onClose={() => setStoppedRunId('')} onExport={format => exportRun(run.run_id, format)} onOpenDirectory={openReportDirectory} />}
        {detail ? <RunView key={detail.run_id} run={detail} opened={opened} busy={busy} snapshot={snapshot}
            onSkip={() => void command('skip')} onStop={() => void command('stop')}
            onOpenDirectory={() => {
                setError('');
                void openReportDirectory().catch(failure => setError(errorMessage(failure)));
            }} onBack={() => setDetailId('')} onExport={format => {
                setError('');
                void exportRun(detail.run_id, format).catch(failure => setError(errorMessage(failure)));
            }} /> : <>
        <fieldset disabled={running || busy} className="stress-presets" aria-label="预设">
            {[...presets, 'custom' as const].map(preset => <button type="button" key={preset} aria-pressed={selected === preset} onClick={() => {
                setCustom(preset === 'custom');
                if (preset !== 'custom') setConfig(presetConfig(preset));
            }}><strong>{captions[preset][0]}</strong><small>{captions[preset][1]}</small></button>)}
        </fieldset>
        <section className="stress-summary">
            <div><small>预计总时长</small><strong>{estimateMinutes(config)} 分钟</strong></div>
            <span>{config.tests.length} 项测试 × {config.duration_min} 分钟 × {config.cycles} 轮</span>
            <button type="button" className="btn btn-primary" disabled={running || busy || !capabilities || !!connectionError || !!capabilityError || !config.tests.length}
                onClick={() => void start()}>开始测试</button>
        </section>
        {!connectionError && capabilityError && <p className="monitor-notice" role="status">{capabilityError}。正在重试设备检测。</p>}
        <div className="stress-config">
            <section>
                <h3>测试项目 <small>已选 {config.tests.length} / {tests.length}</small></h3>
                <fieldset className="stress-tests" aria-label="测试项目" disabled={running || busy}>
                    {tests.map(test => <label key={test} className={config.tests.includes(test) ? 'selected' : ''}>
                        <input type="checkbox" checked={config.tests.includes(test)} onChange={() => toggle(test)} />
                        <span><strong>{workloads[test][0]}</strong><small>{config.duration_min} 分钟</small>
                            <span className="stress-description">{workloads[test][1]}</span>
                            {capabilities?.[test]?.available === false && (test !== 'gpu' || config.gpu.renderer === 'vulkan') && <span className="stress-unavailable">{describe(capabilities[test].reason) || '不可用'}</span>}
                        </span>
                    </label>)}
                </fieldset>
            </section>
            <fieldset className="stress-options" disabled={running || busy} aria-label="测试选项">
                <h3>测试选项</h3>
                <span>每项时长</span>
                <div className="monitor-segments" role="group" aria-label="每项时长">
                    {([5, 15, 60] as const).map(minutes => <button type="button" key={minutes} aria-pressed={config.duration_min === minutes}
                        onClick={() => setConfig(previous => ({ ...previous, duration_min: minutes }))}>{minutes} 分钟</button>)}
                </div>
                <label>轮数 <select value={config.cycles} onChange={event => setConfig(previous => ({ ...previous, cycles: Number(event.target.value) }))}>
                    {[1, 2, 3, 4, 5].map(count => <option key={count} value={count}>{count}</option>)}
                </select></label>
                <label>首个错误后停止 <input type="checkbox" checked={config.stop_on_fail}
                    onChange={event => setConfig(previous => ({ ...previous, stop_on_fail: event.target.checked }))} /></label>
                <label>自动导出报告 <input type="checkbox" checked={config.auto_export}
                    onChange={event => setConfig(previous => ({ ...previous, auto_export: event.target.checked }))} /></label>
                {config.tests.includes('disk') && <label>累计写入上限
                    <select value={config.disk_cap_bytes} onChange={event => setConfig(previous => ({ ...previous,
                        disk_cap_bytes: event.target.value as StressConfig['disk_cap_bytes'] }))}>
                        <option value="200000000000">200 GB</option><option value="500000000000">500 GB</option><option value="1000000000000">1 TB</option>
                    </select>
                </label>}
                {config.tests.includes('gpu') && <div className="stress-gpu">
                    <strong>GPU</strong>
                    {config.gpu.renderer === 'vulkan' && <small>{capabilities?.gpu.device_name ?? (capabilities ? '暂无可用设备' : '正在检测设备…')}</small>}
                    <label>渲染器
                        <select value={config.gpu.renderer} onChange={event => updateGpu({ renderer: event.target.value as StressConfig['gpu']['renderer'] })}>
                            {gpuRenderers.map(renderer => <option key={renderer} value={renderer}>{rendererNames[renderer]}</option>)}
                        </select>
                    </label>
                    {config.gpu.renderer === 'rotate' && <small>每 60 秒依次切换 OpenGL、DirectX 12 和 Vulkan。</small>}
                    {config.gpu.renderer === 'dx12' && capabilities?.gpu.device_name?.includes('UHD Graphics 730') &&
                        <small>UHD 730 的 DirectX 12 短测曾报告设备丢失。</small>}
                    {config.gpu.renderer !== 'opengl' && <>
                        <label>光线追踪 <input type="checkbox" checked={config.gpu.ray_tracing}
                            onChange={event => updateGpu({ ray_tracing: event.target.checked })} /></label>
                        {config.gpu.ray_tracing && <small>DirectX 12 和 Vulkan 按显卡与驱动能力启用光线追踪。</small>}
                    </>}
                </div>}
                {config.tests.includes('transient') && <div className="stress-gpu">
                    <strong>瞬态负载</strong>
                    <label>负载时长
                        <select value={transient.period_s} onChange={event => updateTransient({ period_s: event.target.value === '5' ? 5 : 2 })}>
                            <option value={2}>2 秒</option><option value={5}>5 秒</option>
                        </select>
                    </label>
                    <label>负载节奏
                        <select value={transient.duty} onChange={event => updateTransient({ duty: event.target.value === 'asymmetric' ? 'asymmetric' : 'symmetric' })}>
                            <option value="symmetric">对称</option><option value="asymmetric">非对称</option>
                        </select>
                    </label>
                    <small>每周期负载 {transient.period_s} 秒，空闲 {idleSeconds} 秒。</small>
                </div>}
            </fieldset>
        </div>
        <section className="stress-history" aria-label="运行历史">
            <header><h3>运行历史</h3>
                <div className="stress-actions">
                    <select aria-label="选择历史记录" value={historyId} onChange={event => setHistoryId(event.target.value)}>
                        <option value="">最近一次运行</option>
                        {history.map(item => <option value={item.run_id} key={item.run_id}>{new Date(item.started_at).toLocaleString('zh-CN')} · {item.configuration.tests.map(test => workloads[test][0]).join('、')}</option>)}
                    </select>
                    <button type="button" className="btn btn-secondary" onClick={() => void refreshHistory()}>刷新</button>
                    {shownRun?.finished_at && <button type="button" className="btn btn-secondary"
                        onClick={() => setDetailId(shownRun.run_id)}>查看详情</button>}
                </div>
            </header>
            {historyError && <p role="alert">无法读取运行历史。{historyError}</p>}
            {shownRun?.finished_at ? <p>{new Date(shownRun.started_at).toLocaleString('zh-CN')} · {states[shownRun.state] ?? shownRun.state}
                {shownRun.reason && ' · ' + describe(shownRun.reason)}</p> : <p>暂无运行记录</p>}
        </section>
        </>}
    </div>;
}

let root: ReturnType<typeof createRoot> | undefined;
export function setStressActive(active: boolean) {
    if (!root && active) {
        const host = document.getElementById('stress-root');
        if (host) root = createRoot(host);
    }
    root?.render(<StressPage active={active} />);
}
