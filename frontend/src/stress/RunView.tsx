import { useEffect, useState } from 'react';
import { duration, RunCharts } from './RunCharts.tsx';
import { readingFor, readingForDisplay } from '../monitor/telemetry.ts';
import type { Telemetry } from '../monitor/telemetry.ts';
import { errorMessage } from '../shared.ts';
import { stressRequest } from './api.ts';
import type { RunDetails, RunPhase, StressRun } from './api.ts';
import { describe, graphicsSummary, rendererNames, states, workloads } from './labels.ts';

const number = new Intl.NumberFormat('zh-CN', { maximumFractionDigits: 1 });

function metric(value: number | null | undefined, unit = '', scale = 1) {
    return value == null ? '—' : number.format(value / scale) + (unit ? ' ' + unit : '');
}

function phaseMetrics(phase: RunPhase, run: StressRun, snapshot?: Telemetry, gpu?: string): [string, string][] {
    const values = phase.metrics;
    const fields: [string, string][] = [['错误', metric(phase.errors)]];
    const add = (label: string, value: number | null | undefined, unit?: string, scale?: number) => {
        fields.push([label, metric(value, unit, scale)]);
    };
    const reading = (id: string) => {
        const item = readingForDisplay(readingFor(snapshot, id, gpu), Date.now());
        return item?.status === 'read' ? item.value : null;
    };

    switch (phase.test) {
        case 'cpu':
        case 'cache':
            add('工作线程', values?.workers);
            add('吞吐', values?.rate, phase.test === 'cache' ? 'GB/s' : 'G ops/s', 1e9);
            add('已校验块', phase.verified);
            if (phase.test === 'cache') add('已处理', values?.work, 'GB', 1e9);
            if (values?.kernel) fields.push(['内核', [values.kernel, values.instruction_set].filter(Boolean).join(' · ')]);
            break;
        case 'ram':
            add('已完成轮次', values?.passes);
            add('测试容量', values?.allocated_bytes, 'GiB', 2 ** 30);
            add('吞吐', values?.rate, 'GB/s', 1e9);
            add('累计校验', phase.bytes_verified ?? phase.verified, 'GB', 1e9);
            add('持久错误', values?.stored_errors);
            add('瞬态错误', values?.read_errors);
            fields.push(['校验模式', values?.pattern
                ? [values.pattern, values.pattern_index != null && values.pattern_count != null ? values.pattern_index + ' / ' + values.pattern_count : ''].filter(Boolean).join(' · ')
                : values?.memory_stage === 'allocating' ? '正在分配内存' : '—']);
            break;
        case 'gpu':
            add('校验次数', phase.verified);
            add('帧率', values?.frames_per_second, 'FPS');
            add('渲染帧数', values?.frames);
            add('渲染层数', values?.render_layers);
            add('GPU 利用率', reading('gpu_usage'), '%');
            add('GPU 功耗', reading('gpu_power'), 'W');
            if (values?.resolution) fields.push(['分辨率', values.resolution]);
            if (values?.compute_mode) fields.push(['计算负载', values.compute_mode]);
            break;
        case 'vram':
        case 'disk': {
            const vram = phase.test === 'vram';
            add(vram ? '已完成迭代' : '已校验块', phase.verified);
            add('累计写入', phase.bytes_written, vram ? 'GB' : 'MiB', vram ? 1e9 : 2 ** 20);
            add('累计校验', phase.bytes_verified, vram ? 'GB' : 'MiB', vram ? 1e9 : 2 ** 20);
            add('写入带宽', phase.write_bytes_per_second, vram ? 'GB/s' : 'MB/s', vram ? 1e9 : 1e6);
            add('读取带宽', phase.read_bytes_per_second, vram ? 'GB/s' : 'MB/s', vram ? 1e9 : 1e6);
            if (!vram) {
                add('全程写入', run.phases.filter(item => item.test === 'disk').reduce((sum, item) => sum + (item.bytes_written ?? 0), 0), 'GB', 1e9);
                add('全程写入上限', Number(run.configuration.disk_cap_bytes), 'GB', 1e9);
            }
            break;
        }
        case 'power':
            add('CPU 工作线程', values?.workers);
            add('CPU 吞吐', values?.rate, 'GFLOP/s', 1e9);
            add('CPU 已校验块', values?.cpu_checks);
            add('GPU 校验次数', values?.gpu_checks);
            add('GPU 利用率', reading('gpu_usage'), '%');
            add('GPU 功耗', reading('gpu_power'), 'W');
            break;
        case 'transient':
            fields.push([phase.state === 'running' ? '当前负载' : '最后负载', values?.transient_state === 'active' ? '负载中' : values?.transient_state === 'idle' ? '空闲' : '—']);
            add('已完成周期', values?.transient_cycles);
            add('负载时长', values?.transient_on_seconds, '秒');
            add('空闲时长', values?.transient_off_seconds, '秒');
            add('CPU 工作线程', values?.workers);
            add('CPU 吞吐', values?.rate, 'G ops/s', 1e9);
            add('CPU 已校验块', values?.cpu_checks);
            add('GPU 校验次数', values?.gpu_checks);
            add('GPU 利用率', reading('gpu_usage'), '%');
            add('GPU 功耗', reading('gpu_power'), 'W');
            break;
    }
    return fields;
}

export function RunView({ run, opened, busy, snapshot, onSkip, onStop, onBack, onExport, onOpenDirectory }: {
    run: StressRun; opened: boolean; busy: boolean; snapshot?: Telemetry;
    onSkip: () => void; onStop: () => void; onBack: () => void; onExport: (format: string) => void; onOpenDirectory: () => void;
}) {
    const [details, setDetails] = useState<RunDetails>();
    const [detailError, setDetailError] = useState('');
    const [selected, setSelected] = useState('');
    const [full, setFull] = useState(false);
    const running = !run.finished_at;
    const current = run.phases.find(phase => phase.phase_id === run.current_phase_id);
    const phase = current ?? run.phases.find(item => item.phase_id === selected)
        ?? run.phases.filter(item => item.started_at).at(-1) ?? run.phases[0];
    const phaseSeconds = run.configuration.duration_min * 60;
    const gpuDevices = snapshot?.devices.filter(device => device.kind === 'gpu') ?? [];
    const gpu = phase?.device_name ? gpuDevices.find(device => device.name === phase.device_name)?.id
        : gpuDevices.find(device => !device.id.startsWith('gpu-pdh-'))?.id;
    const runGpuName = run.phases.filter(item => item.started_at && item.device_name && ['gpu', 'vram', 'power', 'transient'].includes(item.test)).at(-1)?.device_name;
    const runGpu = runGpuName ? gpuDevices.find(device => device.name === runGpuName)?.id : undefined;
    const timeline = details?.run_id === run.run_id ? details : undefined;
    const actualSeconds = Math.min(run.estimated_seconds, run.elapsed_seconds);

    useEffect(() => {
        if (!opened) return;
        const request = new AbortController();
        let timer = 0;
        let remainingFinalReads = 3;
        async function poll() {
            try {
                const result = await stressRequest<RunDetails>('details', { run_id: run.run_id }, request.signal);
                if (request.signal.aborted) return;
                setDetails(result);
                setDetailError('');
            } catch (error) {
                if (!request.signal.aborted) setDetailError(errorMessage(error));
            } finally {
                if (!request.signal.aborted && (running || --remainingFinalReads > 0)) {
                    timer = window.setTimeout(() => void poll(), running ? 1500 : 2000);
                }
            }
        }
        void poll();
        return () => { request.abort(); window.clearTimeout(timer); };
    }, [opened, run.run_id, running]);

    return <div className="stress-run">
        <section className="stress-run-progress" aria-label="测试进度">
            <div className="stress-run-toolbar">
                <div>
                    <h3>{running ? states[run.state] ?? '运行中' : '测试结果'}</h3>
                    <div className="stress-timer"><strong>{duration(run.elapsed_seconds)}</strong> / {duration(run.estimated_seconds)}</div>
                </div>
                <div>
                    <strong>{phase ? workloads[phase.test][0] : '等待阶段启动'}</strong>
                    {phase && <p>第 {phase.cycle} / {run.configuration.cycles} 轮 · {duration(phase.elapsed_seconds)} / {duration(phaseSeconds)}
                        {current && ' · 剩余 ' + duration(Math.max(0, phaseSeconds - phase.elapsed_seconds))}</p>}
                    {run.reason && <small>{describe(run.reason)}</small>}
                </div>
                <div className="stress-actions">
                    {running ? <>
                        <button type="button" className="btn btn-secondary" disabled={busy || !current || run.state === 'stopping'} onClick={onSkip}>跳过当前项</button>
                        <button type="button" className="btn stress-stop" disabled={busy || run.state === 'stopping'} onClick={onStop}>停止测试</button>
                    </> : <button type="button" className="btn btn-primary" onClick={onBack}>返回配置</button>}
                </div>
            </div>
            <progress max={Math.max(1, run.estimated_seconds)} value={actualSeconds} aria-label="已运行时间占预计时间的比例" />
            {run.report_error && <p role="alert">自动导出失败。{run.report_error}</p>}
        </section>
        <div className="stress-run-grid">
            <div className="stress-run-sidebar">
                {phase && <section className="stress-phase">
                    <header><h3>{workloads[phase.test][0]}</h3><span data-state={phase.state}>{states[phase.state] ?? phase.state}</span></header>
                    {phase.device_name && <p>{phase.device_name}</p>}
                    {phase.gpu_graphics && <p>{graphicsSummary(phase.gpu_graphics)}</p>}
                    {phase.reason && <p>{describe(phase.reason)}</p>}
                    <dl>{phaseMetrics(phase, run, running ? snapshot : undefined, gpu).map(([label, value]) =>
                        <div key={label}><dt>{label}</dt><dd>{value}</dd></div>)}</dl>
                    {!!phase.gpu_renderers?.length && <ul className="stress-renderer-results" aria-label="渲染器结果">
                        {phase.gpu_renderers.map(result => <li key={result.renderer}>
                            <strong>{rendererNames[result.renderer] ?? result.renderer}</strong>
                            <span>{states[result.state] ?? result.state}</span>
                            <small>{result.verified} 次校验 · {result.errors} 个错误{result.reason && ' · ' + describe(result.reason)}</small>
                        </li>)}
                    </ul>}
                </section>}
                {run.phases.length > 1 && <section className="stress-phase">
                    <h3>测试队列</h3>
                    <ol className="stress-queue">{run.phases.map(item => <li key={item.phase_id}>
                        <button type="button" disabled={running} aria-current={item.phase_id === phase?.phase_id ? 'step' : undefined}
                            onClick={() => setSelected(item.phase_id)}>
                            <span>{run.configuration.cycles > 1 ? '第 ' + item.cycle + ' 轮 · ' : ''}{workloads[item.test][0]}</span>
                            <small>{states[item.state] ?? item.state}</small>
                        </button>
                    </li>)}</ol>
                </section>}
            </div>
            <section className="stress-telemetry">
                <header><h3>运行趋势</h3><div className="monitor-segments" role="group" aria-label="运行趋势范围">
                    <button type="button" aria-pressed={!full} onClick={() => setFull(false)}>最近 30 秒</button>
                    <button type="button" aria-pressed={full} onClick={() => setFull(true)}>本次运行</button>
                </div></header>
                {detailError && <p role="alert">无法读取运行详情。{detailError}</p>}
                <RunCharts details={timeline} run={run} gpu={runGpu} full={full} cpu={snapshot?.devices.find(device => device.kind === 'cpu')?.id ?? 'cpu'} />
            </section>
        </div>
        <section className="stress-phase">
            <header><h3>运行日志</h3>
                {!running && <div className="stress-actions">
                    <button type="button" className="btn btn-secondary" onClick={onOpenDirectory}>打开目录</button>
                    {['html', 'txt', 'json'].map(format =>
                        <button key={format} type="button" className="btn btn-secondary" onClick={() => onExport(format)}>导出 {format.toUpperCase()}</button>)}
                </div>}
            </header>
            <RunLog run={run} details={timeline} />
        </section>
    </div>;
}

function RunLog({ run, details }: { run: StressRun; details?: RunDetails }) {
    const entries = [{ at: run.started_at, message: '开始压力测试' }];
    for (const phase of run.phases) {
        const name = '第 ' + phase.cycle + ' 轮 · ' + workloads[phase.test][0];
        if (phase.started_at) entries.push({ at: phase.started_at, message: name + ' · 开始' });
        if (phase.finished_at || phase.state === 'skipped') entries.push({ at: phase.finished_at ?? run.started_at,
            message: [name, states[phase.state] ?? phase.state, describe(phase.reason)].filter(Boolean).join(' · ') });
    }
    for (const event of details?.events ?? []) {
        const phase = run.phases.find(item => item.phase_id === event.phase_id);
        if (!phase) continue;
        const evidence = event.evidence;
        const message = evidence.gpu_graphics ? graphicsSummary(evidence.gpu_graphics)
            : evidence.type === 'renderer_changed' && evidence.message
                ? `切换渲染器 · ${rendererNames[evidence.message as keyof typeof rendererNames] ?? evidence.message}`
                : evidence.type === 'error' || evidence.type === 'renderer_result'
                    ? describe(evidence.message ?? undefined) : null;
        if (message) entries.push({ at: event.at, message: workloads[phase.test][0] + ' · ' + message });
    }
    if (run.finished_at) entries.push({ at: run.finished_at, message: describe(run.reason) || '测试结束' });
    return <ol className="stress-run-log">{entries.sort((a, b) => Date.parse(b.at) - Date.parse(a.at)).map((item, index) =>
        <li key={index}><time>{duration((Date.parse(item.at) - Date.parse(run.started_at)) / 1000)}</time><span>{item.message}</span></li>)}</ol>;
}
