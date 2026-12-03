import { chooseDirectory, element, errorMessage, queryStatus, readOperation } from './shared.ts';
import type { Disableable } from './shared.ts';
import { queryAvailablePatches } from './dashboard.ts';
import type { Patch } from './dashboard.ts';

type PatchView = 'available' | 'installed';
type PatchInstallRequest = { mode: 'offline'; directory: string; patches: string[] } | { mode: 'online'; update_ids: string[] };
type PatchResult = { title?: string; status: string; code?: string | number; message?: string };

const patchList = element('patch-list');
const patchControls = document.querySelectorAll<Disableable>('[data-patch-control]');
const patchListStatus = element('patch-list-status');
const patchInstallButton = element<HTMLButtonElement>('install-selected-patches');
let patchBusy = false;

function selectedUpdateIds() {
    return Array.from(patchList.querySelectorAll<HTMLInputElement>('input:checked'), input => input.value);
}

function setPatchBusy(busy: boolean) {
    patchBusy = busy;
    patchControls.forEach(control => { control.disabled = busy; });
    patchList.querySelectorAll('input').forEach(input => { input.disabled = busy; });
    patchInstallButton.disabled = busy || selectedUpdateIds().length === 0;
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
element('offline-patch-form').addEventListener('submit', event => {
    event.preventDefault();
    const directory = patchDirectory.value.trim();
    if (directory && confirm('将安装该目录中的离线补丁。确认继续？')) {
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

export function installSelectedPatches() {
    const updateIds = selectedUpdateIds();
    if (updateIds.length && confirm('将下载并安装所选补丁，并接受其许可条款。确认继续？')) {
        installPatches({ mode: 'online', update_ids: updateIds });
    }
}

async function installPatches(request: PatchInstallRequest) {
    if (patchBusy) return;
    setPatchBusy(true);
    const status = element('patch-operation-status');
    const log = element('patch-operation-log');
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
        const response = await fetch('/api/v1/patches/install', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', Accept: 'application/x-ndjson' },
            body: JSON.stringify(request)
        });
        const result = await readOperation<{ reboot_required?: boolean; patches?: PatchResult[] }>(response, appendLog);
        status.textContent = result.message;
        if (result.data?.reboot_required) status.textContent += ' 请在方便时手动重启。';
        for (const patch of result.data?.patches || []) {
            const words: Record<string, string> = {
                installed: '已安装', already_installed: '原已安装', not_applicable: '不适用',
                pending_reboot: '等待重启', download_failed: '下载失败', failed: '安装失败',
                unavailable: '更新已不可用', requires_interaction: '需要手动安装'
            };
            appendLog([patch.title, words[patch.status] || patch.status, patch.code, patch.message].filter(Boolean).join(' · '));
        }
    } catch (error) {
        status.textContent = '补丁操作未完成。' + errorMessage(error);
    } finally {
        patchList.replaceChildren();
        patchListStatus.textContent = '补丁操作已结束。如需检查最新状态，请重新查询。';
        setPatchBusy(false);
    }
}
