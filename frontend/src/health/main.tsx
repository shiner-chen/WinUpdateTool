import { createRoot } from 'react-dom/client';
import { useEffect, useState } from 'react';
import { confirmOperation, errorMessage, queryStatus, readOperation, sendJson } from '../shared.ts';
import './health.css';

type Status = 'pending' | 'running' | 'pass' | 'warning' | 'error' | 'unknown' | 'not_applicable';
type Check = { id: string; name: string; status: Status; message: string; source?: string; source_status?: string; detail?: Record<string, unknown> };
type Snapshot = { run_id: string; state: 'running' | 'complete' | 'interrupted'; items: Check[]; started_at: string; finished_at?: string | null; machine?: string; export_directory?: string; export_error?: string };
type Current = { snapshot: Snapshot | null };
type Sensors = { helper: boolean; installer: boolean; driver: boolean };
const labels: Record<Status, string> = { error: '异常', warning: '需关注', unknown: '无法判定', pass: '通过', not_applicable: '不适用', running: '检查中', pending: '等待' };
const sourceLabels: Record<string, string> = { denied: '权限不足', failed: '采集失败', timeout: '采集超时', missing: '缺少工具', unavailable: '读数不可用', partial: '部分读数', partial_history: '日志历史不足', limited: '日志读取受限', interrupted: '检查中断' };
const order: Status[] = ['error', 'warning', 'unknown', 'not_applicable', 'pass', 'running', 'pending'];
const totalGroups: { label: string; tone: string; statuses: Status[] }[] = [
    { label: '异常', tone: 'error', statuses: ['error'] },
    { label: '需关注', tone: 'warning', statuses: ['warning'] },
    { label: '通过', tone: 'pass', statuses: ['pass'] },
    { label: '信息', tone: 'info', statuses: ['unknown', 'not_applicable'] },
];
const symbols: Record<Status, string> = {
    error: '×', warning: '⚠', pass: '✓', unknown: 'ⓘ', not_applicable: 'ⓘ', running: '↻', pending: '·',
};
const formats = ['html', 'txt', 'json'] as const;

function HealthPage() {
    const [snapshot, setSnapshot] = useState<Snapshot | null>(null);
    const [sensors, setSensors] = useState<Sensors | null>(null);
    const [starting, setStarting] = useState(false);
    const [exporting, setExporting] = useState(false);
    const [openingDirectory, setOpeningDirectory] = useState(false);
    const [installing, setInstalling] = useState(false);
    const [message, setMessage] = useState('');
    const [autoExport, setAutoExport] = useState(false);
    const [savingSettings, setSavingSettings] = useState(true);
    const [format, setFormat] = useState<(typeof formats)[number]>('html');
    const running = starting || snapshot?.state === 'running';
    const reportReady = !!snapshot && !running;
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

    async function exportReport() {
        if (!snapshot || !reportReady || exporting) return;
        setExporting(true);
        setMessage('');
        try {
            const { path } = await sendJson<{ path: string }>(`health/report/${snapshot.run_id}/export`, 'POST', { format });
            setMessage(`报告已保存至 ${path}`);
        } catch (error) { setMessage(`报告导出失败。${errorMessage(error)}`); }
        finally { setExporting(false); }
    }

    async function openReportDirectory() {
        setOpeningDirectory(true);
        try {
            await sendJson('health/open-report-directory', 'POST', {});
        } catch (error) { setMessage(`无法打开报告目录。${errorMessage(error)}`); }
        finally { setOpeningDirectory(false); }
    }

    const sortedItems = snapshot?.items.slice().sort((a, b) => order.indexOf(a.status) - order.indexOf(b.status)) ?? [];
    const elapsed = snapshot?.finished_at && Math.round((Date.parse(snapshot.finished_at) - Date.parse(snapshot.started_at)) / 1000);
    const runningItem = sortedItems.find(item => item.status === 'running');

    return <div className="health-view">
        {snapshot && <HardwareSummary snapshot={snapshot} />}
        <section className="health-panel health-run" aria-label="检查操作">
            <div className="health-run-row">
                <div className="health-run-summary">
                    <h3>{running ? runningItem?.name ?? '正在准备检查' : snapshot ? '最近一次检查' : '设备健康巡检'}</h3>
                    {snapshot ? <div className="health-run-meta">
                        <time dateTime={snapshot.started_at}>{new Date(snapshot.started_at).toLocaleString('zh-CN', { hour12: false })}</time>
                        <span>{completed} / {snapshot.items.length} 项完成</span>
                        {typeof elapsed === 'number' && elapsed >= 0 && <span>{elapsed} 秒</span>}
                        {snapshot.state === 'interrupted' && <span>检查中断</span>}
                    </div> : !running && <p>运行检查以查看硬件和系统状态。</p>}
                </div>
                <div className="health-actions">
                    <label className="health-auto-export">
                        <input type="checkbox" checked={autoExport} disabled={running || savingSettings} onChange={event => void saveAutoExport(event.target.checked)} />
                        自动导出报告
                    </label>
                    <div className="health-report-controls">
                        <select aria-label="报告格式" value={format} disabled={!reportReady || exporting} onChange={event => setFormat(event.target.value as typeof format)}>
                            {formats.map(option => <option key={option} value={option}>{option.toUpperCase()}</option>)}
                        </select>
                        <button type="button" className="btn btn-secondary" disabled={!reportReady || exporting} onClick={exportReport}>
                            {exporting ? '正在导出…' : '导出报告'}
                        </button>
                        <button type="button" className="btn btn-secondary" disabled={openingDirectory} onClick={openReportDirectory}>打开目录</button>
                    </div>
                    <button className="btn btn-primary" disabled={running || savingSettings || installing} onClick={start}>
                        {running ? '正在检查…' : snapshot ? '重新检查' : '开始检查'}
                    </button>
                </div>
            </div>
            {running && <progress aria-label="健康检查进度" value={snapshot?.state === 'running' ? completed : undefined} max={snapshot?.items.length || 1} />}
        </section>
        {message && <p role="status" className="health-notice">{message}</p>}
        {snapshot?.export_error && <p role="alert" className="health-notice">自动导出失败。{snapshot.export_error}</p>}
        {snapshot?.export_directory && <p className="health-notice">报告已保存至 {snapshot.export_directory}</p>}
        {snapshot && <>
            <ul className="health-totals" aria-label="结果统计">
                {totalGroups.map(({ label, tone, statuses }) => <li className="health-panel" key={tone} data-tone={tone}>
                    <strong>{snapshot.items.filter(item => statuses.includes(item.status)).length}</strong>
                    <span>{label}</span>
                </li>)}
            </ul>
            <section className="health-results" aria-label="检查项目">
                {sortedItems.map(item => <ResultCard item={item} key={item.id} />)}
            </section>
        </>}
        <section className="health-panel health-sensors" aria-label="传感器设置">
            <h3>硬件传感器</h3>
            <p>{sensors ? `${sensors.helper ? 'LibreHardwareMonitor 可用' : '采集程序缺失'} · ${sensors.driver ? 'PawnIO 已安装' : 'PawnIO 未安装'}` : '正在读取状态…'}</p>
            {sensors?.helper && !sensors.installer && !sensors.driver && <p>请从 PawnIO 官网安装驱动。</p>}
            {sensors?.helper && sensors.installer && !sensors.driver && <button className="btn btn-secondary" disabled={running || installing} onClick={installSensor}>{installing ? '正在安装…' : '安装 PawnIO'}</button>}
        </section>
    </div>;
}

function HardwareSummary({ snapshot }: { snapshot: Snapshot }) {
    const evidence = (id: string) => snapshot.items.find(item => item.id === id)?.detail;
    const processors = evidence('microcode')?.processors as { name?: string }[] | undefined;
    const modules = evidence('memory')?.modules as { capacity_bytes?: string; configured_mts?: number }[] | undefined;
    const memoryBytes = modules?.reduce((sum, module) => sum + (Number(module.capacity_bytes) || 0), 0) ?? 0;
    const memorySpeed = modules?.[0]?.configured_mts;
    const disks = evidence('smart')?.disks as { number: number; temperature_c?: number }[] | undefined;
    const cpuTemperature = evidence('cpu_idle')?.avg_temperature_c;
    const machineInfo = [snapshot.machine, processors?.[0]?.name, memoryBytes ? `${(memoryBytes / 2 ** 30).toLocaleString('zh-CN', { maximumFractionDigits: 1 })} GiB 内存` : undefined, memorySpeed ? `${memorySpeed} MT/s` : undefined].filter(Boolean);
    const diskTemperatures = disks?.filter(disk => typeof disk.temperature_c === 'number') ?? [];
    if (!machineInfo.length && typeof cpuTemperature !== 'number' && !diskTemperatures.length) return null;

    return <section className="health-hardware" aria-label="本次巡检硬件概览">
        {machineInfo.length > 0 && <p>{machineInfo.join(' · ')}</p>}
        <div className="health-readings">
            {typeof cpuTemperature === 'number' && <span>CPU 平均温度 <strong>{cpuTemperature} °C</strong></span>}
            {diskTemperatures.map(disk => <span key={disk.number}>磁盘 {disk.number} <strong>{disk.temperature_c} °C</strong></span>)}
        </div>
    </section>;
}

function ResultCard({ item }: { item: Check }) {
    const source = [item.source, sourceLabels[item.source_status || '']].filter(Boolean).join(' · ');
    const detail = item.detail && Object.keys(item.detail).length > 0 ? item.detail : undefined;
    const fields = highlightFields[item.id];
    const highlights = detail && fields ? pickReadings(detail, fields) : {};
    const collection = highlightCollections[item.id];
    const rows = collection ? detail?.[collection.key] : undefined;
    if (collection && Array.isArray(rows) && rows.length) {
        highlights[collection.key] = rows.slice(0, 2).map(row => pickReadings(row, collection.fields));
    }
    const remaining = detail && Object.fromEntries(Object.entries(detail).filter(([key]) =>
        key === collection?.key || !Object.hasOwn(highlights, key)
    ));

    return <article className="health-result" data-status={item.status}>
        <span className="health-result-icon" aria-hidden="true">{symbols[item.status]}</span>
        <div className="health-result-body">
            <header>
                <h3>{item.name}</h3>
                <span className="health-result-status">{labels[item.status]}</span>
            </header>
            {item.message && <p className="health-result-message">{item.message}</p>}
            {Object.keys(highlights).length > 0 && <Evidence value={highlights} />}
            {(source || (remaining && Object.keys(remaining).length > 0)) && <details className="health-result-details">
                <summary>采集详情</summary>
                {source && <p>{source}</p>}
                {remaining && Object.keys(remaining).length > 0 && <Evidence value={remaining} />}
            </details>}
            {item.id === 'stability' && item.status !== 'pending' && item.status !== 'running' && <button
                className="btn btn-secondary health-diagnostic-link"
                onClick={() => document.querySelector<HTMLElement>('[data-page="diagnostic"]')?.click()}
            >打开故障诊断</button>}
        </div>
    </article>;
}

const highlightFields: Record<string, string[]> = {
    bios: ['version', 'released', 'vendor'],
    tpm: ['spec', 'ready', 'firmware'],
    secure_boot: ['enabled', 'uefi_ca_2023'],
    activation: ['edition'],
    cpu_idle: ['avg_temperature_c', 'max_temperature_c', 'avg_load_pct'],
    disk_space: ['volume', 'free_pct'],
    stability: ['days'],
};

const highlightCollections: Record<string, { key: string; fields: string[] }> = {
    microcode: { key: 'processors', fields: ['name', 'revision'] },
    smart: { key: 'disks', fields: ['model', 'health', 'life_remaining_pct', 'temperature_c'] },
};

function pickReadings(detail: Record<string, unknown>, fields: string[]) {
    const readings: Record<string, unknown> = {};
    for (const field of fields) {
        const value = detail[field];
        if (typeof value === 'number' || typeof value === 'boolean' || typeof value === 'string') readings[field] = value;
    }
    return readings;
}

const evidenceLabels: Record<string, string> = {
    number: '磁盘编号', bus: '总线', media_type: '介质', size_bytes: '容量 (字节)', partition_style: '分区样式', partitions: '分区数',
    sources: '数据来源', source: '来源', status: '状态', detail: '说明',
    storage_status: 'Windows 存储可靠性状态', nvme_status: '原生 NVMe 状态', smartctl_status: 'smartctl 状态', smart_exit_status: 'smartctl 退出状态',
    power_cycle_count: '通电次数', trim_supported: '支持 TRIM', predict_failure: '预测故障', critical_warning: 'NVMe 警告位',
    spare_pct: '可用备用空间 (%)', estimated_spare_pct: '估算备用空间 (%)', spare_threshold_pct: '备用空间告警阈值 (%)',
    reallocated_sectors: '重映射扇区', pending_sectors: '待处理扇区', offline_uncorrectable_sectors: '离线不可校正扇区',
    retired_blocks: '已退役块', grown_bad_blocks: '新增坏块', program_failures: '闪存编程失败', erase_failures: '闪存擦除失败',
    uncorrected: '已报告的不可校正错误', reported_uncorrected: '已报告的不可校正错误', interface_crc_errors: '接口 CRC 错误',
    read_uncorrected: '不可校正读取错误', write_uncorrected: '不可校正写入错误', nand_bytes_written: '闪存累计写入 (字节)',
    ata_errors: 'ATA 错误日志计数', error_log_count: 'ATA 错误日志计数', error_log_entries: 'NVMe 错误日志条数',
    devices: '设备', disks: '磁盘', modules: '内存条', processors: '处理器', adapters: '显卡', licenses: '授权', events: '事件',
    name: '名称', model: '型号', vendor: '厂商', version: '版本', firmware: '固件', board: '主板', released: '发布日期',
    code: '问题码', meaning: '含义', identifier: '标识', revision: '修订号', slot: '插槽', bank: '插槽组',
    smart: 'SMART 通过', smart_source: 'SMART 来源', health: 'Windows 健康状态', life_remaining_pct: '剩余寿命 (%)',
    free_bytes: '可用空间 (字节)', total_bytes: '总容量 (字节)', free_pct: '可用空间 (%)', threshold_bytes: '告警门限 (字节)',
    bytes_read: '累计读取 (字节)', bytes_written: '累计写入 (字节)', temperature_c: '温度 (°C)', coverage: '日志覆盖',
    edition: 'Windows 版本', spec: '规格', ready: '已就绪', enabled: '已启用', uefi_ca_2023: '2023 证书', volume: '卷', days: '采集天数',
    avg_temperature_c: '平均温度 (°C)', max_temperature_c: '最高温度 (°C)', avg_load_pct: '平均负载 (%)',
    power_on_hours: '通电时间 (小时)', power_cycles: '通电次数', unsafe_shutdowns: '异常断电次数', media_errors: '介质错误'
};

function Evidence({value}: {value: unknown}) {
    if (Array.isArray(value)) return value.length ? <ol>{value.map((item, i) => <li key={i}><Evidence value={item} /></li>)}</ol> : <span>无记录</span>;
    if (value !== null && typeof value === 'object') return <dl className="health-evidence">{Object.entries(value).filter(([key]) => key !== 'metric_sources').map(([key, item]) => <div key={key}><dt>{evidenceLabels[key] ?? key.replaceAll('_', ' ')}</dt><dd><Evidence value={item} /></dd></div>)}</dl>;
    return <span>{value == null ? '未读取' : typeof value === 'boolean' ? value ? '是' : '否' : String(value)}</span>;
}

const host = document.getElementById('health-root');
if (host) window.addEventListener('health-open', () => createRoot(host).render(<HealthPage />), { once: true });
