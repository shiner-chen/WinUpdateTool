import { refreshDashboardSettings } from './dashboard.ts';
import { confirmOperation, element, errorMessage, queryStatus, readOperation } from './shared.ts';
import type { ApiResponse, LogLevel } from './shared.ts';
import { refreshPowerStatus } from './power.ts';
import { recordRun } from './settings.ts';
import type { Run } from './settings.ts';

type Log = (message: string, level: LogLevel) => void;
type ReadTask = { query: string };
type WriteTask = {
    endpoint: string;
    method: 'POST' | 'PUT';
    body: () => object | Promise<object>;
};
type Task = ReadTask | WriteTask | { unavailable: string };
export type PlanEntry = { id: string; name: string };

const power = (endpoint: string, body: object): WriteTask => ({
    endpoint: 'power/' + endpoint,
    method: 'PUT',
    body: () => body,
});

const tasks: Readonly<Record<string, Task>> = {
    driver_update: { unavailable: '请在「驱动管理」中选择适配的驱动包并登录 ADLINK 下载。' },
    driver_backup: {
        endpoint: 'drivers/backup',
        method: 'POST',
        body: () => ({ backup_path: element<HTMLInputElement>('driver-backup-path').value.trim() }),
    },
    driver_inventory: { query: 'drivers/list' },
    patch_install: {
        endpoint: 'patches/install',
        method: 'POST',
        body: async () => {
            const { data } = await queryStatus<{ patches: string }>('settings/directories');
            return { mode: 'offline', directory: data.patches, patches: ['all'] };
        },
    },
    patch_backup: {
        endpoint: 'patches/backup',
        method: 'POST',
        body: () => ({ directory: element<HTMLInputElement>('patch-directory').value.trim() }),
    },
    patch_installed: { query: 'patches/installed' },
    set_high_performance: power('mode', { mode: 'high_performance' }),
    disable_usb_power_save: power('usb-selective-suspend', { action: 'disable' }),
    disable_usb_redirect: power('usb-redirection', { action: 'disable' }),
    disable_sleep: power('sleep', { action: 'disable' }),
    power_status: { query: 'system/status' },
    firewall_status: { query: 'system/firewall' },
    enable_firewall: { endpoint: 'system/firewall', method: 'PUT', body: () => ({ action: 'enable' }) },
    disable_firewall: { endpoint: 'system/firewall', method: 'PUT', body: () => ({ action: 'disable' }) },
    automatic_updates_status: { query: 'system/automatic-updates' },
    enable_automatic_updates: { endpoint: 'system/automatic-updates', method: 'PUT', body: () => ({ action: 'enable' }) },
    disable_automatic_updates: { endpoint: 'system/automatic-updates', method: 'PUT', body: () => ({ action: 'disable' }) },
    defender_status: { query: 'system/defender' },
    enable_defender: { endpoint: 'system/defender', method: 'PUT', body: () => ({ action: 'enable' }) },
    disable_defender: { endpoint: 'system/defender', method: 'PUT', body: () => ({ action: 'disable' }) },
    disable_network_power_save: { endpoint: 'system/network-power', method: 'PUT', body: () => ({}) },
    network_power_status: { query: 'system/network-power' },
    set_small_dump: { endpoint: 'diagnostic/dump-type', method: 'PUT', body: () => ({}) },
    collect_bsod: { unavailable: '请从「故障诊断」选择转储文件和诊断包保存目录。' },
    system_information: { query: 'diagnostic/overview' },
    hardware_information: { query: 'diagnostic/hardware' },
    dump_type: { query: 'diagnostic/dump-type' },
};

function findTask(id: string): Task {
    return Object.hasOwn(tasks, id) ? tasks[id] : { unavailable: '当前版本无法执行此任务。' };
}

export function taskUnavailable(id: string): string | undefined {
    const task = findTask(id);
    if ('unavailable' in task) return task.unavailable;
}

const planLog = element('log-container');
const functionsLog = element('functions-log');
const startButton = element<HTMLButtonElement>('start-optimization');
let running = false;
let ready = false;
let plan: readonly PlanEntry[] = [];

function updateRunControls() {
    startButton.disabled = running || !ready || plan.length === 0;
    document.dispatchEvent(new Event('task-running-changed'));
}

export function setOptimizationPlan(entries: readonly PlanEntry[], loaded: boolean) {
    plan = entries;
    ready = loaded;
    updateRunControls();
}

function addLog(logContainer: HTMLElement, message: string, level: LogLevel = 'info', data?: unknown) {
    const entry = document.createElement('div');
    entry.className = 'log-entry ' + level;
    entry.textContent = '[' + new Date().toLocaleTimeString('zh-CN', { hour12: false }) + '] ' + message;
    logContainer.append(entry);
    if (data != null) {
        const details = document.createElement('details');
        const summary = document.createElement('summary');
        const content = document.createElement('pre');
        summary.textContent = '查看结果';
        content.textContent = JSON.stringify(data, null, 2);
        details.append(summary, content);
        logContainer.append(details);
    }
    logContainer.scrollTop = logContainer.scrollHeight;
}

function showProgress(message: string, completed: number, total: number) {
    const percent = Math.round(completed / total * 100) + '%';
    element('progress-text').textContent = message;
    element('progress-percent').textContent = percent;
    element('progress-bar').style.width = percent;
}

type Source = { status: string };
type ResultData = {
    sources?: Source[];
    reboot_required?: boolean;
    current_type?: string;
    no_packages?: boolean;
};

async function runTask(task: ReadTask | WriteTask, log: Log): Promise<ApiResponse<ResultData>> {
    if ('query' in task) return queryStatus<ResultData>(task.query);
    const body = await task.body();
    const response = await fetch('/api/v1/' + task.endpoint, {
        method: task.method,
        headers: { 'Content-Type': 'application/json', Accept: 'application/x-ndjson' },
        body: JSON.stringify(body),
    });
    const result = await readOperation<ResultData>(response, log);
    return { ...result, success: response.ok && result.success };
}

export async function startOptimization() {
    if (startButton.disabled) return;
    await runTasks(plan, planLog, '确认执行默认计划吗？', showProgress);
}

export function isTaskRunning() {
    return running;
}

export async function executeSelected(entries: readonly PlanEntry[]) {
    if (!entries.length) return false;
    return runTasks(entries, functionsLog, '确认执行所选任务吗？');
}

async function runTasks(
    entries: readonly PlanEntry[],
    logContainer: HTMLElement,
    confirmation: string,
    progress?: typeof showProgress,
) {
    if (running) return false;
    const changes = entries.filter(({ id }) => 'endpoint' in findTask(id));
    if (changes.length && !(await confirmOperation(confirmation))) return false;

    if (running) return false;
    running = true;
    updateRunControls();
    if (progress) element('progress-section').style.display = 'block';
    logContainer.replaceChildren();
    const run: Run = { source: progress ? 'default_plan' : 'selected_tasks', started_at: Date.now(), log: [] };
    const log = (message: string, level: LogLevel = 'info', data?: unknown) => {
        addLog(logContainer, message, level, data);
        if (run.log.length < 300 || level !== 'info') {
            if (run.log.length === 300) run.log.splice(150, 1);
            run.log.push({ text: message.slice(0, 1500), level });
        }
    };
    let succeeded = 0;
    let failed = 0;
    let skipped = 0;
    try {
        for (const [index, { id, name }] of entries.entries()) {
            progress?.('正在执行：' + name, index, entries.length);
            const task = findTask(id);
            if ('unavailable' in task) {
                skipped++;
                log(name + ' · 已跳过。' + task.unavailable, 'warning');
                continue;
            }
            log('正在执行：' + name);
            try {
                const result = await runTask(task, (message, level) => log(name + ' · ' + message, level));
                if (id === 'patch_install' && result.success && result.data?.no_packages) {
                    skipped++;
                    log(name + ' · 已跳过。' + result.message, 'warning', result.data);
                    continue;
                }
                // The dump-type query only requires the CrashControl setting. File inventory is supplementary.
                const sources = id === 'dump_type' && result.data?.current_type ? [] : result.data?.sources;
                const unread = sources?.filter(({ status }) => status !== 'read' && status !== 'empty') ?? [];
                let outcome = '成功';
                let level: LogLevel = 'success';
                if (!result.success || (sources?.length && unread.length === sources.length)) {
                    outcome = '失败';
                    level = 'error';
                } else if (unread.length) {
                    outcome = '部分完成';
                    level = 'warning';
                }
                if (level === 'success') succeeded++;
                else failed++;
                const reboot = result.data?.reboot_required ? ' 请在方便时手动重启。' : '';
                log(name + ' · ' + outcome + '。' + result.message + reboot, level, result.data);
            } catch (error) {
                failed++;
                log(name + ' · 失败。' + errorMessage(error), 'error');
            }
        }
        const summary = '执行结束 · ' + succeeded + ' 项成功，' + failed + ' 项未全部完成，' + skipped + ' 项跳过';
        progress?.(summary, entries.length, entries.length);
        log(summary, failed || skipped ? 'warning' : 'success');
        try {
            await recordRun(run);
        } catch (error) {
            addLog(logContainer, '保存任务历史失败。' + errorMessage(error), 'warning');
        }
        return true;
    } finally {
        running = false;
        updateRunControls();
        if (changes.some(({ id }) => {
            const task = findTask(id);
            return 'endpoint' in task && task.endpoint.startsWith('power/');
        })) void refreshPowerStatus();
        if (changes.some(({ id }) => {
            const task = findTask(id);
            return 'endpoint' in task && ['system/firewall', 'system/defender', 'system/automatic-updates'].includes(task.endpoint);
        })) {
            void refreshDashboardSettings();
        }
    }
}
