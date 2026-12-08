import { refreshDashboardSettings } from './dashboard.ts';
import { runOnlineDriverUpdate } from './drivers.ts';
import { confirmOperation, element, errorMessage, queryStatus, readOperation } from './shared.ts';
import type { ApiResponse, LogLevel } from './shared.ts';
import { refreshPowerStatus } from './power.ts';
import { recordRun } from './settings.ts';
import type { Run } from './settings.ts';
import { offlinePatchWaitMessage, refreshOfflinePatchQueue } from './offline-patch-queue.ts';
import type { OfflinePatchQueue, PlanOutcome, SavedPlanRun } from './offline-patch-queue.ts';

type Log = (message: string, level: LogLevel) => void;
type ReadTask = { query: string };
type WriteTask = {
    endpoint: string;
    method: 'POST' | 'PUT';
    body: () => object | Promise<object>;
};
type DriverUpdateTask = { driverUpdate: true };
type Task = ReadTask | WriteTask | DriverUpdateTask | { unavailable: string };
export type PlanEntry = { id: string; name: string };

const power = (endpoint: string, body: object): WriteTask => ({
    endpoint: 'power/' + endpoint,
    method: 'PUT',
    body: () => body,
});

const tasks: Readonly<Record<string, Task>> = {
    driver_update: { driverUpdate: true },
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
let patchQueue: OfflinePatchQueue | null = null;
let checkingPatchReboot = false;
const resumePlan = element<HTMLButtonElement>('resume-patch-plan');
const resumeStatus = element('plan-patch-resume-status');

document.addEventListener('offline-patch-queue', event => {
    patchQueue = (event as CustomEvent<OfflinePatchQueue | null>).detail;
    updateRunControls();
    if (patchQueue?.plan_run && !running) showSavedPlan(patchQueue.plan_run);
});

resumePlan.addEventListener('click', async () => {
    const saved = patchQueue?.plan_run;
    if (!saved || resumePlan.disabled) return;
    if (!patchQueue?.waiting) {
        await runTasks(saved.entries, planLog, '确认继续执行上次暂停的计划吗？', showProgress, saved);
        return;
    }
    checkingPatchReboot = true;
    updateRunControls();
    resumeStatus.textContent = '正在重新检查 Windows 重启状态…';
    let feedback = '';
    try {
        const queue = await refreshOfflinePatchQueue();
        if (queue?.waiting) feedback = '检查完成。';
    } catch (error) {
        feedback = '检查重启状态失败。' + errorMessage(error) + ' ';
    } finally {
        checkingPatchReboot = false;
        updateRunControls();
    }
    if (feedback) resumeStatus.textContent = feedback + resumeStatus.textContent;
});

type TaskState = 'pending' | 'running' | 'success' | 'error' | 'warning' | 'skipped';
const stateLabels: Record<TaskState, string> = {
    pending: '待执行', running: '执行中', success: '通过', error: '错误', warning: '警告', skipped: '跳过',
};
type PlanTaskView = { badge: HTMLButtonElement; reason: HTMLParagraphElement; logs: HTMLDivElement };
const planTaskViews = new Map<string, PlanTaskView>();

export function planTaskView(entry: PlanEntry): PlanTaskView {
    const existing = planTaskViews.get(entry.id);
    if (existing) return existing;

    const badge = document.createElement('button');
    badge.type = 'button';
    const reason = document.createElement('p');
    reason.className = 'plan-task-reason';
    const logs = document.createElement('div');
    logs.className = 'log-container plan-task-log';
    logs.id = 'plan-task-log-' + entry.id;
    logs.setAttribute('aria-label', entry.name + '执行日志');
    badge.setAttribute('aria-controls', logs.id);
    badge.addEventListener('click', () => {
        logs.hidden = !logs.hidden;
        badge.setAttribute('aria-expanded', String(!logs.hidden));
    });
    const view = { badge, reason, logs };
    planTaskViews.set(entry.id, view);
    setTaskState(view, 'pending');
    return view;
}

function setTaskState(view: PlanTaskView | undefined, state: TaskState, reason = '') {
    if (!view) return;
    view.badge.className = 'plan-task-status ' + state;
    view.badge.textContent = stateLabels[state];
    view.badge.disabled = state === 'pending';
    view.badge.title = state === 'pending' ? '' : '查看该任务的执行日志';
    view.reason.textContent = reason;
    view.reason.hidden = !reason;
    if (state === 'pending') {
        view.logs.replaceChildren();
        view.logs.hidden = true;
        view.badge.setAttribute('aria-expanded', 'false');
    }
}

function updateRunControls() {
    const saved = patchQueue?.plan_run;
    const needsQueue = !!patchQueue && plan.some(entry => entry.id === 'patch_install');
    startButton.disabled = running || !ready || plan.length === 0 || !!saved || needsQueue;
    resumePlan.disabled = running || checkingPatchReboot;
    resumePlan.hidden = !saved;
    resumePlan.textContent = patchQueue?.waiting ? '重新检查重启状态' : '继续执行计划';
    resumeStatus.hidden = !saved && !needsQueue;
    if (saved) {
        const next = patchQueue?.waiting ? offlinePatchWaitMessage(patchQueue) : '可以继续上次暂停的执行计划。';
        resumeStatus.textContent = next + ' 剩余 ' + (patchQueue?.remaining ?? 0) + ' 项补丁，' + (saved.entries.length - saved.index - 1) + ' 项计划任务。';
    } else if (needsQueue) {
        resumeStatus.textContent = '请先在「系统补丁」中继续上次暂停的离线安装。';
    }
    document.dispatchEvent(new Event('task-running-changed'));
}

export function setOptimizationPlan(entries: readonly PlanEntry[], loaded: boolean) {
    plan = entries;
    ready = loaded;
    updateRunControls();
    if (patchQueue?.plan_run && !running) showSavedPlan(patchQueue.plan_run);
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

function showSavedPlan(saved: SavedPlanRun) {
    for (const { id, state, reason } of saved.outcomes) {
        const view = planTaskViews.get(id);
        if (!view) continue;
        view.logs.replaceChildren();
        addLog(view.logs, reason || stateLabels[state], state === 'skipped' ? 'warning' : state);
        setTaskState(view, state, state === 'success' ? '' : reason);
    }
    const view = planTaskViews.get('patch_install');
    if (view) setTaskState(view, 'warning', patchQueue?.waiting ? '补丁安装已暂停，等待重启。' : '补丁安装已暂停，可以继续。');
}

type Source = { status: string };
type ResultData = {
    sources?: Source[];
    reboot_required?: boolean;
    current_type?: string;
    no_packages?: boolean;
    skipped?: boolean;
    paused?: boolean;
    need_reboot?: boolean;
    partial?: boolean;
    registry_success?: boolean;
    devices_modified?: number;
    settings_changed?: number;
    changed_adapters?: number;
    drivers?: { status: string }[];
    packages?: { status: string }[];
    patches?: { status: string }[];
};

async function runTask(task: ReadTask | WriteTask | DriverUpdateTask, log: Log): Promise<ApiResponse<ResultData>> {
    if ('query' in task) return queryStatus<ResultData>(task.query);
    if ('driverUpdate' in task) return runDriverUpdate(log);
    const body = await task.body();
    const response = await fetch('/api/v1/' + task.endpoint, {
        method: task.method,
        headers: { 'Content-Type': 'application/json', Accept: 'application/x-ndjson' },
        body: JSON.stringify(body),
    });
    const result = await readOperation<ResultData>(response, (message, level) => {
        if (!message.startsWith('离线补丁安装进度 ')) log(message, level);
    });
    return { ...result, success: response.ok && result.success };
}

async function runDriverUpdate(log: Log): Promise<ApiResponse<ResultData>> {
    const { data } = await queryStatus<{ install: string; download: string }>('settings/directories');
    const sources = [
        { name: 'INF 驱动导入', endpoint: 'drivers/update', body: { mode: 'offline', directory: data.install } },
        { name: '离线驱动包安装', endpoint: 'drivers/install-packages', body: { directory: data.download || null } },
    ];
    for (const source of sources) {
        log('正在尝试' + source.name + '。', 'info');
        const result = await runTask({ endpoint: source.endpoint, method: 'POST', body: () => source.body }, log);
        if (result.success || result.error_code !== 'DRIVER_SOURCE_EMPTY') {
            return { ...result, message: source.name + '。' + result.message };
        }
        log(source.name + '已跳过。' + result.message, 'warning');
    }
    log('等待选择 ADLINK 官网驱动包并登录。', 'info');
    return runOnlineDriverUpdate(log);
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
    saved?: SavedPlanRun,
) {
    if (running) return false;
    const changes = entries.filter(({ id }) => {
        const task = findTask(id);
        return 'endpoint' in task || 'driverUpdate' in task;
    });
    if (changes.length && !(await confirmOperation(confirmation))) return false;

    if (running) return false;
    running = true;
    updateRunControls();
    if (progress) {
        element('progress-section').style.display = 'block';
        for (const view of planTaskViews.values()) setTaskState(view, 'pending');
        if (saved) showSavedPlan(saved);
    }
    logContainer.replaceChildren();
    const run: Run = { source: progress ? 'default_plan' : 'selected_tasks', started_at: Date.now(), log: [] };
    const log = (message: string, level: LogLevel = 'info', data?: unknown) => {
        addLog(logContainer, message, level, data);
        if (run.log.length < 300 || level !== 'info') {
            if (run.log.length === 300) run.log.splice(150, 1);
            run.log.push({ text: message.slice(0, 1500), level });
        }
    };
    const outcomes: PlanOutcome[] = [...(saved?.outcomes ?? [])];
    let paused = false;
    let finished = saved?.index ?? 0;
    try {
        for (const [index, { id, name }] of entries.entries()) {
            if (index < finished) continue;
            const finish = (state: PlanOutcome['state'], reason: string) => {
                outcomes.push({ id, state, reason: reason.slice(0, 500) });
                setTaskState(progress ? planTaskViews.get(id) : undefined, state, state === 'success' ? '' : reason);
                finished = index + 1;
            };
            progress?.('正在执行：' + name, index, entries.length);
            const task = findTask(id);
            const view = progress ? planTaskViews.get(id) : undefined;
            const taskLog = (message: string, level: LogLevel = 'info', data?: unknown) => {
                log(name + ' · ' + message, level, data);
                if (view) addLog(view.logs, message, level, data);
            };
            setTaskState(view, 'running');
            if ('unavailable' in task) {
                taskLog('已跳过。' + task.unavailable, 'warning');
                finish('skipped', task.unavailable);
                continue;
            }
            taskLog('正在执行');
            try {
                const resumingPatch = saved && index === saved.index;
                const result = resumingPatch
                    ? await runTask({ method: 'POST', endpoint: 'patches/offline-queue', body: () => ({}) }, taskLog)
                    : await runTask(id === 'patch_install' && progress && 'body' in task ? {
                        ...task,
                        body: async () => ({ ...await task.body(), plan_run: { entries, index, outcomes } }),
                    } : task, taskLog);
                if (id === 'patch_install' && (result.data?.paused || !result.success)) {
                    const queue = await refreshOfflinePatchQueue();
                    if (result.data?.paused || queue) {
                        paused = true;
                        taskLog(result.message, 'warning', result.data);
                        setTaskState(view, 'warning', result.message);
                        break;
                    }
                }
                if (resumingPatch) await refreshOfflinePatchQueue();
                if (result.success && (result.data?.skipped || (id === 'patch_install' && result.data?.no_packages))) {
                    taskLog('已跳过。' + result.message, 'warning', result.data);
                    finish('skipped', result.message);
                    continue;
                }
                // The dump-type query only requires the CrashControl setting. File inventory is supplementary.
                const sources = id === 'dump_type' && result.data?.current_type ? [] : result.data?.sources;
                const unread = sources?.filter(({ status }) => status !== 'read' && status !== 'empty') ?? [];
                const data = result.data;
                const rebootRequired = data?.reboot_required || data?.need_reboot;
                const partial = data?.partial || data?.registry_success ||
                    Boolean(data?.devices_modified || data?.settings_changed || data?.changed_adapters) ||
                    [data?.drivers, data?.packages, data?.patches].some(items =>
                        Array.isArray(items) && items.some(item => ['processed', 'installed', 'already_installed', 'pending_reboot'].includes(item.status)));
                let level: 'success' | 'error' | 'warning' = 'success';
                let outcome = '通过';
                if (!result.success || (sources?.length && unread.length === sources.length)) {
                    level = partial && !result.success ? 'warning' : 'error';
                    outcome = level === 'warning' ? '部分完成' : '错误';
                } else if (unread.length || rebootRequired || data?.patches?.some(item => item.status === 'verify_after_reboot')) {
                    level = 'warning';
                    outcome = rebootRequired ? '需要重启' : unread.length ? '部分完成' : '重启后待确认';
                }
                const reboot = rebootRequired ? ' 请在方便时手动重启。' : '';
                const errorCode = !result.success && result.error_code &&
                    ['enable_firewall', 'enable_automatic_updates', 'enable_defender'].includes(id)
                    ? ' [' + result.error_code + ']' : '';
                const incompleteSources = unread.length ? '（' + unread.length + '/' + sources!.length + ' 个数据来源未完整读取）' : '';
                const reason = result.message + incompleteSources + errorCode + reboot;
                taskLog(outcome + '。' + reason, level, result.data);
                finish(level, outcome + '。' + reason);
            } catch (error) {
                const reason = errorMessage(error);
                taskLog('错误。' + reason, 'error');
                if (id === 'patch_install') {
                    const queue = await refreshOfflinePatchQueue().catch(() => patchQueue);
                    if (queue || saved) {
                        paused = true;
                        setTaskState(view, 'warning', reason);
                        break;
                    }
                }
                finish('error', reason);
            }
        }
        const counts = { success: 0, warning: 0, error: 0, skipped: 0 };
        for (const { state } of outcomes) counts[state]++;
        const summary = paused ? '执行已暂停。请查看离线补丁状态。'
            : '执行结束 · ' + counts.success + ' 项通过，' + counts.warning + ' 项警告，' + counts.error + ' 项错误，' + counts.skipped + ' 项跳过';
        progress?.(summary, finished, entries.length);
        log(summary, paused || counts.error || counts.warning || counts.skipped ? 'warning' : 'success');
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
