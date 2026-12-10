import { createRoot } from 'react-dom/client';
import { useEffect, useState } from 'react';
import { confirmOperation, errorMessage, queryStatus, readOperation } from '../shared.ts';
import './health.css';

type Status = 'pending' | 'running' | 'pass' | 'warning' | 'error' | 'unknown' | 'not_applicable';
type Check = { id: string; name: string; status: Status; message: string; source?: string; source_status?: string; detail?: Record<string, unknown> };
type Snapshot = { run_id: string; state: 'running' | 'complete' | 'interrupted'; items: Check[]; started_at: string; machine?: string; export_directory?: string; export_error?: string };
type Current = { snapshot: Snapshot | null };
type Sensors = { helper: boolean; installer: boolean; driver: boolean };
const labels: Record<Status, string> = { error: '异常', warning: '需关注', unknown: '无法判定', pass: '通过', not_applicable: '不适用', running: '检查中', pending: '等待' };
const sourceLabels: Record<string, string> = { denied: '权限不足', failed: '采集失败', timeout: '采集超时', missing: '缺少工具', unavailable: '读数不可用', partial: '部分读数', partial_history: '日志历史不足', limited: '日志读取受限', interrupted: '检查中断' };
const order = Object.keys(labels) as Status[];
const formats = ['html', 'txt', 'json'] as const;

function HealthPage() {
    const [snapshot, setSnapshot] = useState<Snapshot | null>(null);
    const [sensors, setSensors] = useState<Sensors | null>(null);
    const [starting, setStarting] = useState(false);
    const [installing, setInstalling] = useState(false);
    const [message, setMessage] = useState('');
    const [autoExport, setAutoExport] = useState(false);
    const [savingSettings, setSavingSettings] = useState(true);
    const [format, setFormat] = useState<(typeof formats)[number]>('html');
    const running = starting || snapshot?.state === 'running';
    const completed = snapshot?.items.filter(item => item.status !== 'pending' && item.status !== 'running').length ?? 0;

    useEffect(() => {
        let alive = true;
        let timer: number | undefined;
        async function refresh() {
            try {
                const { data } = await queryStatus<Current>('health/run/current');
                if (alive) setSnapshot(data.snapshot);
            } catch (error) {
                if (alive) setMessage(errorMessage(error));
            } finally {
                if (alive && running) timer = window.setTimeout(refresh, 1200);
            }
        }
        void refresh();
        return () => { alive = false; window.clearTimeout(timer); };
    }, [running]);

    useEffect(() => {
        queryStatus<Sensors>('health/sensors').then(result => setSensors(result.data)).catch(error => setMessage(errorMessage(error)));
    }, []);

    useEffect(() => {
        queryStatus<{ auto_export: boolean }>('health/settings')
            .then(({ data }) => setAutoExport(data.auto_export))
            .catch(error => setMessage(errorMessage(error)))
            .finally(() => setSavingSettings(false));
    }, []);

    async function saveAutoExport(enabled: boolean) {
        setSavingSettings(true);
        setMessage('');
        try {
            const response = await fetch('/api/v1/health/settings', {
                method: 'POST', headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ auto_export: enabled })
            });
            const result = await readOperation<{ auto_export: boolean }>(response, () => {});
            if (!result.success) throw new Error(result.message);
            setAutoExport(result.data.auto_export);
        } catch (error) { setMessage(errorMessage(error)); }
        finally { setSavingSettings(false); }
    }

    async function start() {
        setStarting(true);
        setMessage('');
        try {
            const response = await fetch('/api/v1/health/run', {
                method: 'POST', headers: { 'Content-Type': 'application/json', Accept: 'application/x-ndjson' },
                body: JSON.stringify({ auto_export: autoExport })
            });
            const result = await readOperation<Current>(response, () => {});
            if (!result.success && response.status !== 409) throw new Error(result.message);
            if (result.data?.snapshot) setSnapshot(result.data.snapshot);
        } catch (error) { setMessage(errorMessage(error)); }
        finally { setStarting(false); }
    }

    async function installSensor() {
        if (!await confirmOperation('安装 PawnIO 需要管理员权限。继续后 Windows 将请求授权。')) return;
        setInstalling(true);
        setMessage('');
        try {
            const response = await fetch('/api/v1/health/sensors/install', { method: 'POST' });
            const result = await readOperation<Sensors>(response, () => {});
            if (!result.success) throw new Error(result.message);
            setSensors(result.data);
            setMessage(result.message);
        } catch (error) { setMessage(errorMessage(error)); }
        finally { setInstalling(false); }
    }

    async function downloadReport() {
        if (!snapshot) return;
        try {
            const response = await fetch(`/api/v1/health/report/${snapshot.run_id}?format=${format}`, { cache: 'no-store' });
            if (!response.ok) throw new Error((await response.json()).message || '报告导出失败');
            const url = URL.createObjectURL(await response.blob());
            const link = document.createElement('a');
            link.href = url;
            link.download = `Adlink-Health-${snapshot.run_id}.${format}`;
            link.click();
            window.setTimeout(() => URL.revokeObjectURL(url), 10_000);
        } catch (error) { setMessage(errorMessage(error)); }
    }

    return <div className="health-view">
        <section className="card health-toolbar">
            <button className="btn btn-primary" disabled={running || savingSettings} onClick={start}>{running ? '正在检查…' : '开始检查'}</button>
            <label><input type="checkbox" checked={autoExport} disabled={running || savingSettings} onChange={event => void saveAutoExport(event.target.checked)} /> 自动导出报告</label>
            <div className="health-report-controls">
                <select aria-label="报告格式" value={format} onChange={event => setFormat(event.target.value as typeof format)}>
                    {formats.map(option => <option key={option} value={option}>{option.toUpperCase()}</option>)}
                </select>
                <button className="btn btn-secondary" disabled={!snapshot || snapshot.state === 'running'} onClick={downloadReport}>导出报告</button>
            </div>
        </section>
        {message && <p role="status" className="health-notice">{message}</p>}
        {snapshot && <>
            <section className="card" aria-label="检查摘要">
                <div className="health-summary">
                    <strong>{snapshot.machine || '健康检查'}</strong>
                    <time dateTime={snapshot.started_at}>{new Date(snapshot.started_at).toLocaleString()}</time>
                    <span>{completed} / {snapshot.items.length} 项完成</span>
                    {snapshot.state === 'interrupted' && <span>检查中断</span>}
                </div>
                {running && <progress aria-label="健康检查进度" value={completed} max={snapshot.items.length} />}
                <ul className="health-totals">
                    {order.slice(0,5).map(status => <li key={status} data-status={status}>{labels[status]} {snapshot.items.filter(item => item.status === status).length}</li>)}
                </ul>
                {snapshot.export_error && <p role="alert">自动导出失败。{snapshot.export_error}</p>}
                {snapshot.export_directory && <p>报告已保存至 {snapshot.export_directory}</p>}
            </section>
            <section className="card" aria-label="检查项目">
                {snapshot.items.slice().sort((a,b) => order.indexOf(a.status) - order.indexOf(b.status)).map(item => <details className="health-check" key={item.id}>
                    <summary><strong>{item.name}</strong><span data-status={item.status}>{labels[item.status]}</span><span>{item.message}</span></summary>
                    <p>{[item.source, sourceLabels[item.source_status || '']].filter(Boolean).join(' · ')}</p>
                    {item.detail && <Evidence value={item.detail} />}
                    {item.id === 'stability' && <button className="btn btn-secondary" onClick={() => document.querySelector<HTMLElement>('[data-page="diagnostic"]')?.click()}>打开故障诊断</button>}
                </details>)}
            </section>
        </>}
        <section className="card health-toolbar" aria-label="传感器设置">
            <strong>硬件传感器</strong>
            <span>{sensors ? `${sensors.helper ? 'LibreHardwareMonitor 可用' : '采集程序缺失'} · ${sensors.driver ? 'PawnIO 已安装' : 'PawnIO 未安装'}` : '正在读取状态…'}</span>
            {sensors?.helper && !sensors.installer && !sensors.driver && <span>请从 PawnIO 官网安装驱动。</span>}
            {sensors?.helper && sensors.installer && !sensors.driver && <button className="btn btn-secondary" disabled={running || installing} onClick={installSensor}>{installing ? '正在安装…' : '安装 PawnIO'}</button>}
        </section>
    </div>;
}

const evidenceLabels: Record<string, string> = {
    devices: '设备', disks: '磁盘', modules: '内存条', processors: '处理器', adapters: '显卡', licenses: '授权', events: '事件',
    name: '名称', model: '型号', vendor: '厂商', version: '版本', firmware: '固件', board: '主板', released: '发布日期',
    code: '问题码', meaning: '含义', identifier: '标识', revision: '修订号', slot: '插槽', bank: '插槽组',
    smart: 'SMART 通过', smart_source: 'SMART 来源', health: 'Windows 健康状态', life_remaining_pct: '剩余寿命 (%)',
    free_bytes: '可用空间 (字节)', total_bytes: '总容量 (字节)', free_pct: '可用空间 (%)', threshold_bytes: '告警门限 (字节)',
    bytes_read: '累计读取 (字节)', bytes_written: '累计写入 (字节)', temperature_c: '温度 (°C)', coverage: '日志覆盖',
    power_on_hours: '通电时间 (小时)', power_cycles: '通电次数', unsafe_shutdowns: '异常断电次数', media_errors: '介质错误'
};

function Evidence({value}: {value: unknown}) {
    if (Array.isArray(value)) return value.length ? <ol>{value.map((item, i) => <li key={i}><Evidence value={item} /></li>)}</ol> : <span>无记录</span>;
    if (value !== null && typeof value === 'object') return <dl className="health-evidence">{Object.entries(value).map(([key, item]) => <div key={key}><dt>{evidenceLabels[key] ?? key.replaceAll('_', ' ')}</dt><dd><Evidence value={item} /></dd></div>)}</dl>;
    return <span>{value == null ? '未读取' : typeof value === 'boolean' ? value ? '是' : '否' : String(value)}</span>;
}

const host = document.getElementById('health-root');
if (host) window.addEventListener('health-open', () => createRoot(host).render(<HealthPage />), { once: true });
