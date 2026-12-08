import { confirmOperation, chooseDirectory, element, errorMessage, queryStatus, readOperation } from './shared.ts';
import type { Disableable } from './shared.ts';
import { queryAvailablePatches } from './dashboard.ts';
import type { Patch } from './dashboard.ts';

type PatchView = 'available' | 'installed';
type PatchInstallRequest = { mode: 'offline'; directory: string; patches: string[] } | { mode: 'online'; update_ids: string[] } | { mode: 'catalog'; directory: string; update_ids: string[]; install: boolean };
type PatchResult = { path?: string; title?: string; status: string; code?: string | number; message?: string };

const patchList = element('patch-list');
const patchControls = document.querySelectorAll<Disableable>('[data-patch-control]');
const patchListStatus = element('patch-list-status');
const patchInstallButton = element<HTMLButtonElement>('install-selected-patches');
const downloadSelected = element<HTMLButtonElement>('download-selected-patches');
const downloadAndInstallSelected = element<HTMLButtonElement>('download-install-selected-patches');
let patchBusy = false;

function selectedUpdateIds() {
    return Array.from(patchList.querySelectorAll<HTMLInputElement>('input:checked'), input => input.value);
}

function setPatchBusy(busy: boolean) {
    patchBusy = busy;
    patchControls.forEach(control => { control.disabled = busy; });
    patchList.querySelectorAll('input').forEach(input => { input.disabled = busy; });
    const noSelection = selectedUpdateIds().length === 0;
    patchInstallButton.disabled = busy || noSelection;
    downloadSelected.disabled = downloadAndInstallSelected.disabled = busy || noSelection;
}

const patchDirectory = element<HTMLInputElement>('patch-directory');
const browsePatchDirectory = element<HTMLButtonElement>('browse-patch-directory');
const directoryStatus = element('patch-directory-status');

browsePatchDirectory.addEventListener('click', async () => {
    if (patchBusy) return;
    directoryStatus.hidden = true;
    setPatchBusy(true);
    try {
        const directory = await chooseDirectory(patchDirectory.value.trim());
        if (directory !== null) patchDirectory.value = directory;
    } catch (error) {
        directoryStatus.hidden = false;
        directoryStatus.textContent = '无法打开文件夹选择器。' + errorMessage(error);
    } finally {
        setPatchBusy(false);
        browsePatchDirectory.focus();
    }
});

patchList.addEventListener('change', () => setPatchBusy(patchBusy));
element('offline-patch-form').addEventListener('submit', async event => {
    event.preventDefault();
    const directory = patchDirectory.value.trim();
    if (directory && await confirmOperation('将安装该目录中的离线补丁。确认继续？')) {
        installPatches({ mode: 'offline', directory, patches: ['all'] });
    }
});

export async function loadPatches(view: PatchView) {
    if (patchBusy) return;
    patchList.replaceChildren();
    setPatchBusy(true);
    patchListStatus.textContent = view === 'available' ? '正在查询可用补丁，可能需要几分钟…' : '正在读取已安装补丁…';
    try {
        const result = view === 'available' ? await queryAvailablePatches() : await queryStatus<{ patches: Patch[] }>('patches/installed');
        patchListStatus.textContent = result.message;
        for (const patch of result.data.patches) {
            const item = document.createElement('li');
            const label = document.createElement('label');
            if (view === 'available' && patch.update_id) {
                const input = document.createElement('input');
                input.type = 'checkbox';
                input.value = patch.update_id;
                label.append(input, ' ');
            }
            const text = [patch.kb_id, patch.title, patch.install_date].filter(Boolean);
            if (view === 'available' && patch.size_mb) text.push(patch.size_mb + ' MB');
            label.append(text.join(' · '));
            item.append(label);
            patchList.append(item);
        }
    } catch (error) {
        patchListStatus.textContent = '查询失败。' + errorMessage(error);
    } finally {
        setPatchBusy(false);
    }
}

async function downloadPatches(install: boolean) {
    const updateIds = selectedUpdateIds();
    const directory = patchDirectory.value.trim();
    if (!updateIds.length || patchBusy) return;
    if (!directory) {
        directoryStatus.hidden = false;
        directoryStatus.textContent = '请选择补丁保存目录。';
        patchDirectory.focus();
        return;
    }
    directoryStatus.hidden = true;
    if (install && !(await confirmOperation('将下载并安装所选补丁，安装文件保留在指定目录。确认继续？'))) return;
    void installPatches({ mode: 'catalog', directory, update_ids: updateIds, install });
}

downloadSelected.addEventListener('click', () => downloadPatches(false));
downloadAndInstallSelected.addEventListener('click', () => downloadPatches(true));

export async function installSelectedPatches() {
    const updateIds = selectedUpdateIds();
    if (updateIds.length && await confirmOperation('将下载并安装所选补丁，并接受其许可条款。确认继续？')) {
        installPatches({ mode: 'online', update_ids: updateIds });
    }
}

async function installPatches(request: PatchInstallRequest) {
    if (patchBusy) return;
    setPatchBusy(true);
    const status = element('patch-operation-status');
    const log = element('patch-operation-log');
    const progressRow = element('patch-download-progress-row');
    const progress = element<HTMLProgressElement>('patch-download-progress');
    const percentLabel = element('patch-download-percent');
    progressRow.hidden = true;
    progress.removeAttribute('value');
    percentLabel.textContent = '';
    log.replaceChildren();
    status.textContent = '正在处理补丁…';
    const appendLog = (message: string) => {
        const entry = document.createElement('div');
        entry.className = 'log-entry';
        entry.textContent = message;
        log.append(entry);
        log.scrollTop = log.scrollHeight;
    };
    try {
        const endpoint = request.mode === 'catalog' ? 'download' : 'install';
        const payload = request.mode === 'catalog'
            ? { directory: request.directory, update_ids: request.update_ids, install: request.install }
            : request;
        const response = await fetch('/api/v1/patches/' + endpoint, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', Accept: 'application/x-ndjson' },
            body: JSON.stringify(payload)
        });
        const result = await readOperation<{ reboot_required?: boolean; patches?: PatchResult[] }>(response, message => {
            if (request.mode !== 'offline') {
                if (message === '补丁下载进度 开始') {
                    status.textContent = '正在下载所选补丁…';
                    progressRow.hidden = false;
                    return;
                }
                if (message === '补丁下载进度 结束') {
                    progressRow.hidden = true;
                    status.textContent = '正在处理下载结果…';
                    return;
                }
                const match = /^补丁下载进度 (100|[0-9]{1,2})%$/.exec(message);
                if (match && !progressRow.hidden) {
                    progress.value = Number(match[1]);
                    percentLabel.textContent = match[1] + '%';
                    return;
                }
                if (message.includes('[INFO]') && message.includes('正在安装 ')) {
                    status.textContent = '正在安装所选补丁…';
                }
            }
            appendLog(message);
        });
        status.textContent = result.message;
        if (result.data?.reboot_required) status.textContent += ' 请在方便时手动重启。';
        for (const patch of result.data?.patches || []) {
            const words: Record<string, string> = {
                downloaded: '已下载', installed: '已安装', already_installed: '原已安装', not_applicable: '不适用',
                pending_reboot: '等待重启', download_failed: '下载失败', failed: '安装失败',
                unavailable: '更新已不可用', requires_interaction: '需要手动安装'
            };
            appendLog([patch.title, words[patch.status] || patch.status, patch.code, patch.message, patch.path].filter(Boolean).join(' · '));
        }
    } catch (error) {
        status.textContent = '补丁操作未完成。' + errorMessage(error);
    } finally {
        progressRow.hidden = true;
        if (request.mode !== 'catalog' || request.install) {
            patchList.replaceChildren();
        }
        if (request.mode !== 'catalog' || request.install) {
            patchListStatus.textContent = '补丁操作已结束。如需检查最新状态，请重新查询。';
        }
        setPatchBusy(false);
    }
}
