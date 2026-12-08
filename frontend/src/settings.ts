import { confirmOperation, downloadText, element, errorMessage, queryStatus, sendJson } from './shared.ts';
import type { LogLevel } from './shared.ts';

const defaults = { backup: 'C:\\DriverBackup', install: 'C:\\DriverBackup', download: '', patches: 'C:\\WindowsPatches', logs: '' };
type Directories = typeof defaults;
const keys = Object.keys(defaults) as (keyof Directories)[];
const fields = Object.fromEntries(keys.map(key => [key, element<HTMLInputElement>('config-dir-' + key)])) as Record<keyof Directories, HTMLInputElement>;
const status = element('config-status');
const save = element<HTMLButtonElement>('config-save');
const reset = element<HTMLButtonElement>('config-reset');
const targets = {
    backup: ['driver-backup-path'],
    install: ['driver-install-path'],
    download: ['driver-download-path', 'driver-packages-path'],
    patches: ['patch-directory'],
    logs: [],
};

function applyDirectories(values: Directories, preserveEdits = false) {
    for (const key of keys) {
        fields[key].value = values[key];
        for (const id of targets[key]) {
            const input = element<HTMLInputElement>(id);
            if (!preserveEdits || input.value === input.defaultValue) input.value = values[key];
        }
    }
}

export async function loadDirectories() {
    try {
        const { data } = await queryStatus<Directories>('settings/directories');
        applyDirectories(data, true);
    } catch (error) {
        applyDirectories(defaults, true);
        status.textContent = '读取目录配置失败。' + errorMessage(error);
    } finally {
        save.disabled = reset.disabled = false;
    }
}

async function persistDirectories(values: Directories) {
    if (save.disabled) return;
    save.disabled = reset.disabled = true;
    for (const key of keys) fields[key].disabled = true;
    status.textContent = '正在保存目录配置…';
    try {
        applyDirectories(await sendJson<Directories>('settings/directories', 'PUT', values));
        status.textContent = '目录配置已保存。';
    } catch (error) {
        status.textContent = '保存目录失败。' + errorMessage(error);
    } finally {
        save.disabled = reset.disabled = false;
        for (const key of keys) fields[key].disabled = false;
    }
}

export function saveConfig() {
    const values = Object.fromEntries(keys.map(key => [key, fields[key].value.trim()])) as Directories;
    return persistDirectories(values);
}

export async function resetConfig() {
    if (await confirmOperation('确认恢复默认目录吗？')) return persistDirectories(defaults);
}

export type Run = {
    source: 'default_plan' | 'selected_tasks';
    started_at: number;
    log: { text: string; level: LogLevel }[];
};

const historyList = element('history-list');
const historyStatus = element('history-status');
const search = element<HTMLInputElement>('history-search');
const level = element<HTMLSelectElement>('history-level');
const exportHistory = element<HTMLButtonElement>('history-export');
let history: Run[] = [];

function historyHeading(run: Run) {
    return new Date(run.started_at).toLocaleString('zh-CN') + ' · ' +
        (run.source === 'default_plan' ? '默认计划' : '自选任务');
}

function matchingHistory() {
    const keyword = search.value.trim().toLowerCase();
    return history.map(run => ({
        ...run,
        log: run.log.filter(entry => (!level.value || entry.level === level.value) &&
            (!keyword || entry.text.toLowerCase().includes(keyword) || historyHeading(run).toLowerCase().includes(keyword))),
    })).filter(run => run.log.length > 0);
}

function renderHistory() {
    const matches = matchingHistory();
    exportHistory.disabled = matches.length === 0;
    historyList.replaceChildren(...matches.map(run => {
        const details = document.createElement('details');
        const summary = document.createElement('summary');
        summary.textContent = historyHeading(run) + ' · ' + run.log.length + ' 条';
        const log = document.createElement('div');
        log.className = 'log-container';
        for (const entry of run.log) {
            const row = document.createElement('div');
            row.className = 'log-entry ' + entry.level;
            row.textContent = entry.text;
            log.append(row);
        }
        details.append(summary, log);
        return details;
    }));
    historyStatus.textContent = matches.length ? matches.length + ' 次执行记录。' : '没有符合条件的记录。';
}

export async function loadHistory() {
    try {
        const { data } = await queryStatus<Run[]>('history');
        history = data;
        renderHistory();
    } catch (error) {
        historyStatus.textContent = '读取任务历史失败。' + errorMessage(error);
    }
}

export async function recordRun(run: Run) {
    await sendJson('history', 'POST', run);
    if (element('config').classList.contains('active')) await loadHistory();
}

search.addEventListener('input', renderHistory);
level.addEventListener('change', renderHistory);
exportHistory.addEventListener('click', () => {
    const text = matchingHistory().map(run => historyHeading(run) + '\r\n' +
        run.log.map(entry => entry.text).join('\r\n')).join('\r\n\r\n');
    downloadText('adlink-task-history.txt', '\uFEFF' + text, 'text/plain;charset=utf-8');
});
