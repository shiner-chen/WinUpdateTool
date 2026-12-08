import { chooseDirectory, confirmOperation, downloadText, element, errorMessage, queryStatus, sendJson } from './shared.ts';
import type { LogLevel } from './shared.ts';

const defaults = { backup: 'C:\\DriverBackup', install: 'C:\\DriverBackup', download: '', patches: 'C:\\WindowsPatches', logs: '', diagnostics: '' };
type Directories = typeof defaults;
type DirectoryKey = keyof Directories;
const keys = Object.keys(defaults) as DirectoryKey[];
const fields = Object.fromEntries(keys.map(key => [key, element<HTMLInputElement>('config-dir-' + key)])) as Record<DirectoryKey, HTMLInputElement>;
const browsers = keys.map(key => element<HTMLButtonElement>('browse-config-dir-' + key));
const status = element('config-status');
const save = element<HTMLButtonElement>('config-save');
const reset = element<HTMLButtonElement>('config-reset');
const directoryEditors = [
    { key: 'backup', input: 'driver-backup-path', notice: 'driver-backup-status' },
    { key: 'install', input: 'driver-install-path', notice: 'driver-install-status' },
    { key: 'download', input: 'driver-download-path', notice: 'driver-download-status' },
    { key: 'download', input: 'driver-packages-path', notice: 'driver-packages-status' },
] as const;
const editors = directoryEditors.map(({ key, input, notice }) => ({
    key,
    input: element<HTMLInputElement>(input),
    button: element<HTMLButtonElement>('save-' + input),
    notice: element(notice),
}));
const patchDirectory = element<HTMLInputElement>('patch-directory');
let savedDirectories = defaults;
let busy = true;

export function savedDirectory(key: DirectoryKey) {
    return savedDirectories[key];
}

function applyDirectories(values: Directories, changed?: DirectoryKey | 'all') {
    const inputs = [...keys.map(key => ({ key, input: fields[key] })), ...editors];
    for (const { key, input } of inputs) {
        const value = input.value;
        const preserveDraft = changed !== 'all' && changed !== key && value !== input.defaultValue;
        input.defaultValue = values[key];
        input.value = preserveDraft ? value : values[key];
    }
    patchDirectory.value = values.patches;
    const previousDiagnostics = savedDirectories.diagnostics;
    savedDirectories = values;
    if (changed === 'all' || changed === 'diagnostics' || previousDiagnostics !== values.diagnostics) {
        window.dispatchEvent(new Event('diagnostic-directory-changed'));
    }
}

function setBusy(value: boolean) {
    busy = value;
    save.disabled = reset.disabled = value;
    for (const button of browsers) button.disabled = value;
    for (const editor of editors) editor.button.disabled = value;
}

export async function loadDirectories() {
    try {
        const { data } = await queryStatus<Directories>('settings/directories');
        applyDirectories(data);
    } catch (error) {
        applyDirectories(defaults);
        status.textContent = '读取目录配置失败。' + errorMessage(error);
    } finally {
        setBusy(false);
    }
}

async function persistDirectories(method: 'POST' | 'PUT', values: Partial<Directories>, changed: DirectoryKey | 'all') {
    if (busy) throw new Error('目录配置正在读取或保存，请稍后再试。');
    setBusy(true);
    for (const key of keys) fields[key].disabled = true;
    try {
        applyDirectories(await sendJson<Directories>('settings/directories', method, values), changed);
    } finally {
        for (const key of keys) fields[key].disabled = false;
        setBusy(false);
    }
}

export function saveDirectory(key: DirectoryKey, value: string) {
    return persistDirectories('POST', { [key]: value.trim() }, key);
}

async function saveDirectories(values: Directories) {
    status.textContent = '正在保存目录配置…';
    try {
        await persistDirectories('PUT', values, 'all');
        status.textContent = '目录配置已保存。';
    } catch (error) {
        status.textContent = '保存目录失败。' + errorMessage(error);
    }
}

export function saveConfig() {
    const values = Object.fromEntries(keys.map(key => [key, fields[key].value.trim()])) as Directories;
    return saveDirectories(values);
}

export async function resetConfig() {
    if (await confirmOperation('确认恢复默认目录吗？')) return saveDirectories(defaults);
}

for (const [index, key] of keys.entries()) {
    browsers[index].addEventListener('click', async () => {
        setBusy(true);
        try {
            const directory = await chooseDirectory(fields[key].value.trim());
            if (directory !== null) fields[key].value = directory;
        } catch (error) {
            status.textContent = '无法打开文件夹选择器。' + errorMessage(error);
        } finally {
            setBusy(false);
        }
    });
}

for (const { key, input, button, notice } of editors) {
    button.addEventListener('click', async () => {
        notice.hidden = false;
        notice.textContent = '正在保存目录…';
        try {
            await saveDirectory(key, input.value);
            notice.textContent = '目录已保存。';
        } catch (error) {
            notice.textContent = '保存目录失败。' + errorMessage(error);
        }
    });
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
