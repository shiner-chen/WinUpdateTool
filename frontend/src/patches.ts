import { confirmOperation, chooseDirectory, element, errorMessage, queryStatus, readOperation } from './shared.ts';
import type { Disableable } from './shared.ts';
import { queryAvailablePatches } from './dashboard.ts';
import type { Patch } from './dashboard.ts';
import { saveDirectory } from './settings.ts';
import { offlinePatchWaitMessage, refreshOfflinePatchQueue } from './offline-patch-queue.ts';
import type { OfflinePatchQueue } from './offline-patch-queue.ts';

type PatchView = 'available' | 'installed';
type PatchInstallRequest = { mode: 'resume' } | { mode: 'offline'; directory: string; patches: string[] } | { mode: 'online'; update_ids: string[] } | { mode: 'catalog'; directory: string; update_ids: string[]; install: boolean };
type PatchResult = { path?: string; title?: string; status: string; code?: string | number; message?: string };

const patchList = element('patch-list');
const patchControls = document.querySelectorAll<Disableable>('[data-patch-control]');
const patchListStatus = element('patch-list-status');
const patchInstallButton = element<HTMLButtonElement>('install-selected-patches');
const downloadSelected = element<HTMLButtonElement>('download-selected-patches');
const downloadAndInstallSelected = element<HTMLButtonElement>('download-install-selected-patches');
let patchBusy = false;
let patchQueue: OfflinePatchQueue | null = null;
const offlineInstall = element<HTMLButtonElement>('install-offline-patches');
const offlineResume = element<HTMLButtonElement>('resume-offline-patches');
const queueStatus = element('offline-patch-queue-status');

function renderPatchQueue() {
    offlineInstall.disabled = patchBusy || !!patchQueue;
    offlineResume.hidden = !patchQueue || !!patchQueue.plan_run;
    offlineResume.disabled = patchBusy;
    queueStatus.hidden = !patchQueue;
    if (!patchQueue) return;
    const next = patchQueue.waiting ? offlinePatchWaitMessage(patchQueue) : '可以继续处理已保存的补丁队列。';
    const destination = patchQueue.plan_run ? ' 重启后请在仪表盘继续执行计划。' : '';
    const summary = '剩余 ' + patchQueue.remaining + ' 项未安装。';
    const pending = patchQueue.patches.filter(patch => patch.status === 'pending_reboot').map(patch => patch.title).filter(Boolean);
    queueStatus.textContent = next + summary + (pending.length ? ' 等待重启：' + pending.join('、') + '。' : '') + destination;
    offlineResume.textContent = patchQueue.waiting ? '重新检查重启状态'
        : patchQueue.remaining ? '继续安装剩余补丁' : '确认补丁安装结果';
}

document.addEventListener('offline-patch-queue', event => {
    patchQueue = (event as CustomEvent<OfflinePatchQueue | null>).detail;
    renderPatchQueue();
});
offlineResume.addEventListener('click', async () => {
    if (!patchQueue || patchBusy) return;
    if (!patchQueue.waiting) {
        await installPatches({ mode: 'resume' });
        return;
    }
    setPatchBusy(true);
    queueStatus.textContent = '正在重新检查 Windows 重启状态…';
    let feedback = '';
    try {
        const queue = await refreshOfflinePatchQueue();
        if (queue?.waiting) feedback = '检查完成。';
    } catch (error) {
        feedback = '检查重启状态失败。' + errorMessage(error) + ' ';
    } finally {
        setPatchBusy(false);
    }
    if (feedback) queueStatus.textContent = feedback + queueStatus.textContent;
});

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
    renderPatchQueue();
}

const patchDirectory = element<HTMLInputElement>('patch-directory');
const browsePatchDirectory = element<HTMLButtonElement>('browse-patch-directory');
const directoryStatus = element('patch-directory-status');

browsePatchDirectory.addEventListener('click', async () => {
    if (patchBusy) return;
    directoryStatus.hidden = true;
    setPatchBusy(true);
    let errorPrefix = '无法打开文件夹选择器。';
    try {
        const directory = await chooseDirectory(patchDirectory.value);
        if (directory === null || directory === patchDirectory.value) return;
        errorPrefix = '保存目录失败。';
        await saveDirectory('patches', directory);
        directoryStatus.textContent = '离线补丁目录已更新。';
        directoryStatus.hidden = false;
    } catch (error) {
        directoryStatus.hidden = false;
        directoryStatus.textContent = errorPrefix + errorMessage(error);
    } finally {
        setPatchBusy(false);
        browsePatchDirectory.focus();
    }
});

patchList.addEventListener('change', () => setPatchBusy(patchBusy));
element('offline-patch-form').addEventListener('submit', async event => {
    event.preventDefault();
    const directory = patchDirectory.value.trim();
    if (!patchQueue && directory && await confirmOperation('将安装该目录中的离线补丁。确认继续？')) {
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
        browsePatchDirectory.focus();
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
    const offlineProgressRow = element('offline-patch-progress-row');
    const offlineProgress = element<HTMLProgressElement>('offline-patch-progress');
    const offlineProgressLabel = element('offline-patch-progress-label');
    const offlineInstallRequest = request.mode === 'offline' || request.mode === 'resume';
    offlineProgressRow.hidden = !offlineInstallRequest;
    offlineProgress.removeAttribute('value');
    offlineProgressLabel.textContent = '正在准备安装…';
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
        const endpoint = request.mode === 'catalog' ? 'download' : request.mode === 'resume' ? 'offline-queue' : 'install';
        const payload = request.mode === 'catalog'
            ? { directory: request.directory, update_ids: request.update_ids, install: request.install }
            : request;
        const response = await fetch('/api/v1/patches/' + endpoint, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', Accept: 'application/x-ndjson' },
            body: JSON.stringify(payload)
        });
        const result = await readOperation<{ reboot_required?: boolean; patches?: PatchResult[] }>(response, message => {
            const offline = /^离线补丁安装进度 (\d+\/\d+)(?: (\d{1,3}(?:\.\d+)?)%)?$/.exec(message);
            if (offline) {
                if (offlineInstallRequest) {
                    const percent = Number(offline[2]);
                    const current = '第 ' + offline[1] + ' 项';
                    if (!offline[2]) {
                        offlineProgress.removeAttribute('value');
                        offlineProgressLabel.textContent = current + ' · 正在安装…';
                    } else {
                        offlineProgress.value = percent;
                        offlineProgressLabel.textContent = current + ' · ' + (percent === 100 ? '正在确认结果…' : offline[2] + '%');
                    }
                }
                return;
            }
            if (!offlineInstallRequest) {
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
                pending_reboot: '等待重启', reboot_before_install: '需先重启再安装', download_failed: '下载失败', failed: '安装失败',
                unavailable: '更新已不可用', requires_interaction: '需要手动安装', verify_after_reboot: '重启后待确认'
            };
            appendLog([patch.title, words[patch.status] || patch.status, patch.code, patch.message, patch.path].filter(Boolean).join(' · '));
        }
    } catch (error) {
        status.textContent = '补丁操作未完成。' + errorMessage(error);
    } finally {
        if (offlineInstallRequest) {
            try { await refreshOfflinePatchQueue(); } catch (error) { appendLog(errorMessage(error)); }
        }
        offlineProgressRow.hidden = true;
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
