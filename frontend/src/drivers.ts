import { confirmOperation, chooseDirectory, element, errorMessage, queryStatus, readOperation } from './shared.ts';
import type { ApiResponse, Disableable, LogLevel } from './shared.ts';
import { queryDriverInventory } from './dashboard.ts';

type Catalog = {
    model: string | null;
    windows: string;
    models: string[];
    packages: { id: number; name: string; version: string; category: string; windows: string; size_bytes: number }[];
    catalog_url?: string;
};

type DownloadRequest = {
    model: string;
    category: string;
    package_id: number;
    directory: string | null;
    credentials: { email: string; password: string };
    install: boolean;
};

type DriverRequest =
    | { backup_path: string; inf_names: string[] }
    | { mode: 'offline'; directory: string }
    | { directory: string | null };

const driverControls = document.querySelectorAll<Disableable>('[data-driver-control]');
const driverDownloadForm = element<HTMLFormElement>('driver-download-form');
const driverDownloadStatus = element('driver-download-status');
const driverDownloadLog = element('driver-download-log');
const driverDownloadProgress = element<HTMLProgressElement>('driver-download-progress');
const driverDownloadPath = element<HTMLInputElement>('driver-download-path');
let driverCatalog: Catalog | undefined;
const driverBackupPath = element<HTMLInputElement>('driver-backup-path');
const driverBackupStatus = element('driver-backup-status');

const backupList = element('driver-list');
const backupToggle = element<HTMLInputElement>('driver-select-all');
const backupButton = element<HTMLButtonElement>('driver-backup-selected');
const catalogList = element('driver-catalog-list');
const downloadButton = element<HTMLButtonElement>('driver-download-selected');
const installButton = element<HTMLButtonElement>('driver-install-selected');
let driverBusy = false;

type OnlineResult = ApiResponse<{ reboot_required?: boolean; skipped?: boolean; partial?: boolean }>;
const onlineDialog = element<HTMLDialogElement>('plan-online-drivers');
const skipOnline = element<HTMLButtonElement>('skip-plan-online-drivers');
let onlinePlan: { log: (message: string, level: LogLevel) => void; result?: OnlineResult } | undefined;

skipOnline.addEventListener('click', () => { if (!driverBusy) onlineDialog.close(); });
onlineDialog.addEventListener('cancel', event => { if (driverBusy) event.preventDefault(); });

export function runOnlineDriverUpdate(log: (message: string, level: LogLevel) => void): Promise<OnlineResult> {
    if (driverBusy || onlineDialog.open) throw new Error('已有驱动操作正在执行，请稍后重试。');
    const card = element('driver-catalog-card');
    const position = document.createComment('driver catalog');
    const password = element<HTMLInputElement>('driver-download-password');
    card.before(position);
    element('plan-driver-catalog').append(card);
    downloadButton.hidden = true;
    driverDownloadLog.hidden = true;
    driverDownloadProgress.hidden = true;
    driverDownloadStatus.textContent = '';
    password.value = '';
    const context: NonNullable<typeof onlinePlan> = { log };
    onlinePlan = context;
    const completion = new Promise<OnlineResult>(resolve => {
        onlineDialog.addEventListener('close', () => {
            position.replaceWith(card);
            downloadButton.hidden = false;
            password.value = '';
            onlinePlan = undefined;
            resolve(context.result ?? { success: true, message: '已跳过 ADLINK 在线下载安装。', data: { skipped: true } });
        }, { once: true });
    });
    onlineDialog.showModal();
    if (driverDownloadForm.hidden || !driverCatalog?.packages.length) queryDriverCatalog();
    return completion;
}

function selectedIds(list: HTMLElement) {
    return [...new Set(Array.from(list.querySelectorAll<HTMLInputElement>('input:checked'), input => input.value))];
}

function formatSize(bytes: number) {
    return (bytes / 1048576).toLocaleString('zh-CN', { maximumFractionDigits: 1 }) + ' MiB';
}

function updateDriverSelection() {
    const backupIds = selectedIds(backupList);
    const packageIds = new Set(selectedIds(catalogList).map(Number));
    const packages = driverCatalog?.packages.filter(pkg => packageIds.has(pkg.id)) ?? [];
    const packageCount = packages.length;
    const totalBytes = packages.reduce((sum, pkg) => sum + pkg.size_bytes, 0);
    const totalBackups = new Set(Array.from(backupList.querySelectorAll('input'), input => input.value)).size;
    backupToggle.checked = totalBackups > 0 && backupIds.length === totalBackups;
    backupToggle.indeterminate = backupIds.length > 0 && backupIds.length < totalBackups;
    element('driver-inventory-selection').hidden = totalBackups === 0;
    element('driver-backup-count').textContent = '已选 ' + backupIds.length + ' 个驱动包';
    element('driver-package-count').textContent = '已选 ' + packageCount + ' 个' + (packageCount ? ' · ' + formatSize(totalBytes) : '');
    backupButton.disabled = driverBusy || !backupIds.length;
    downloadButton.disabled = driverBusy || !packageCount;
    installButton.disabled = driverBusy || !packageCount;
    for (const list of [catalogList, backupList]) {
        list.querySelectorAll('input').forEach(input => { input.disabled = driverBusy; });
    }
}

function driverOption(id: string, name: string, description: string) {
    const item = document.createElement('li');
    const label = document.createElement('label');
    label.className = 'driver-option';
    const checkbox = document.createElement('input');
    checkbox.type = 'checkbox';
    checkbox.value = id;
    const text = document.createElement('span');
    const title = document.createElement('span');
    title.className = 'driver-option-name';
    title.textContent = name;
    const meta = document.createElement('span');
    meta.className = 'driver-option-meta';
    meta.textContent = description;
    text.append(title, meta);
    label.append(checkbox, text);
    item.append(label);
    return item;
}

catalogList.addEventListener('change', updateDriverSelection);
backupList.addEventListener('change', event => {
    const changed = event.target;
    if (!(changed instanceof HTMLInputElement)) return;
    backupList.querySelectorAll('input').forEach(input => {
        if (input.value === changed.value) input.checked = changed.checked;
    });
    updateDriverSelection();
});
backupToggle.addEventListener('change', () => {
    backupList.querySelectorAll('input').forEach(input => { input.checked = backupToggle.checked; });
    updateDriverSelection();
});
updateDriverSelection();

async function runDriverAction(status: HTMLElement, message: string, action: () => Promise<string>) {
    if (driverBusy) return;
    driverBusy = true;
    skipOnline.disabled = true;
    driverControls.forEach(control => { control.disabled = true; });
    updateDriverSelection();
    status.textContent = message;
    try {
        status.textContent = await action();
    } catch (error) {
        status.textContent = errorMessage(error);
    } finally {
        driverBusy = false;
        skipOnline.disabled = false;
        driverControls.forEach(control => { control.disabled = false; });
        updateDriverSelection();
    }
}

const driverCatalogForm = element('driver-catalog-form');
driverCatalogForm.addEventListener('change', () => {
    driverDownloadForm.hidden = true;
    catalogList.replaceChildren();
    element<HTMLAnchorElement>('driver-catalog-link').hidden = true;
});
driverCatalogForm.addEventListener('submit', event => {
    event.preventDefault();
    queryDriverCatalog();
});

function queryDriverCatalog() {
    const model = element<HTMLSelectElement>('driver-catalog-model');
    if (model.disabled) return;
    const windows = element<HTMLSelectElement>('driver-catalog-windows');
    const status = element('driver-catalog-status');
    const link = element<HTMLAnchorElement>('driver-catalog-link');
    link.hidden = true;
    driverDownloadForm.hidden = true;
    catalogList.replaceChildren();
    const message = model.value ? '正在查询 ADLINK 官网目录…' : '正在识别本机型号…';
    runDriverAction(status, message, async () => {
        const query = new URLSearchParams();
        if (model.value) query.set('model', model.value);
        if (windows.value) query.set('windows', windows.value);
        const result = await queryStatus<Catalog>('drivers/catalog?' + query);
        const data = result.data;
        model.length = 1;
        if (!data.model) model.options[0].textContent = '请选择型号';
        for (const supportedModel of data.models) {
            const option = document.createElement('option');
            option.value = supportedModel;
            option.textContent = supportedModel;
            model.appendChild(option);
        }
        model.value = data.model || '';
        windows.value = data.windows || '';
        driverCatalog = data;
        for (const pkg of data.packages) {
            const metadata = [pkg.category, pkg.version, pkg.windows, formatSize(pkg.size_bytes)]
                .filter(Boolean).join(' · ');
            catalogList.append(driverOption(String(pkg.id), pkg.name, metadata));
        }
        driverDownloadForm.hidden = !data.packages.length;
        if (data.catalog_url) {
            link.href = data.catalog_url;
            link.hidden = false;
        }
        return result.message;
    });
}

element('query-drivers').addEventListener('click', () => {
    const status = element('driver-list-status');
    runDriverAction(status, '正在查询本机驱动…', async () => {
        const previous = new Set(selectedIds(backupList));
        const result = await queryDriverInventory();
        backupList.replaceChildren();
        for (const driver of result.data.drivers) {
            const name = driver.inf_name?.toLowerCase();
            if (!name) continue;
            const metadata = [driver.provider, driver.version, name].filter(Boolean).join(' · ');
            const item = driverOption(name, driver.name, metadata);
            item.querySelector('input')!.checked = previous.has(name);
            backupList.append(item);
        }
        return result.message;
    });
});

function bindDriverDirectory(buttonId: string, input: HTMLInputElement, status: HTMLElement, onSelected?: () => void) {
    element(buttonId).addEventListener('click', () => {
        runDriverAction(status, '正在选择目录…', async () => {
            const directory = await chooseDirectory(input.value.trim());
            if (directory !== null) {
                input.value = directory;
                onSelected?.();
            }
            return '';
        });
    });
}

function appendDriverLog(logs: HTMLElement, line: string, level: LogLevel) {
    const entry = document.createElement('div');
    entry.className = 'log-entry ' + level;
    entry.textContent = line;
    logs.append(entry);
    logs.scrollTop = logs.scrollHeight;
}

async function sendDriverRequest(endpoint: string, payload: DriverRequest | DownloadRequest, onLog: (line: string, level: LogLevel) => void) {
    const response = await fetch('/api/v1/drivers/' + endpoint, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Accept: 'application/x-ndjson' },
        body: JSON.stringify(payload),
    });
    const result = await readOperation<{ reboot_required?: boolean }>(response, onLog) as
        Awaited<ReturnType<typeof readOperation<{ reboot_required?: boolean }>>> & { error_code?: string };
    return { ...result, success: response.ok && result.success };
}

function runDriverRequest(status: HTMLElement, logs: HTMLElement, message: string, endpoint: string, payload: DriverRequest) {
    return runDriverAction(status, message, async () => {
        logs.replaceChildren();
        logs.hidden = false;
        const result = await sendDriverRequest(endpoint, payload, (line, level) => appendDriverLog(logs, line, level));
        const reboot = result.data?.reboot_required ? ' 请在合适的时间手动重启。' : '';
        if (!result.success) throw new Error((result.message || '驱动操作失败') + reboot);
        return result.message + reboot;
    });
}

const driverPackagesPath = element<HTMLInputElement>('driver-packages-path');
let downloadDirectory = driverDownloadPath.value.trim();
function syncDriverDownloadDirectory() {
    const previous = downloadDirectory;
    downloadDirectory = driverDownloadPath.value.trim();
    if (!driverPackagesPath.value.trim() || driverPackagesPath.value.trim() === previous ||
        driverPackagesPath.value === driverPackagesPath.defaultValue) {
        driverPackagesPath.value = downloadDirectory;
    }
}

driverDownloadPath.addEventListener('change', syncDriverDownloadDirectory);
bindDriverDirectory('browse-driver-download', driverDownloadPath, driverDownloadStatus, syncDriverDownloadDirectory);
driverDownloadForm.addEventListener('submit', async event => {
    event.preventDefault();
    if (driverBusy || driverDownloadForm.hidden || !driverCatalog?.model) return;
    const model = driverCatalog.model;
    const ids = new Set(selectedIds(catalogList).map(Number));
    const packages = driverCatalog.packages.filter(pkg => ids.has(pkg.id));
    if (!packages.length) return;
    const planUpdate = onlinePlan;
    const install = Boolean(planUpdate) || event.submitter === installButton;
    if (install && !(await confirmOperation('确认下载并安装所选的 ' + packages.length + ' 个驱动包吗？'))) return;
    if (driverBusy || planUpdate !== onlinePlan) return;
    const email = element<HTMLInputElement>('driver-download-email');
    const password = element<HTMLInputElement>('driver-download-password');
    const credentials = { email: email.value.trim(), password: password.value };
    password.value = '';
    const directory = driverDownloadPath.value.trim() || null;

    await runDriverAction(driverDownloadStatus, '正在处理所选驱动包…', async () => {
        driverDownloadLog.hidden = false;
        driverDownloadLog.replaceChildren();
        driverDownloadProgress.hidden = false;
        driverDownloadProgress.value = 0;
        let completed = 0;
        let succeeded = 0;
        let reboot = false;
        const log = (message: string, level: LogLevel) => {
            appendDriverLog(driverDownloadLog, message, level);
            planUpdate?.log(message, level);
        };
        try {
            for (const pkg of packages) {
                const label = (completed + 1) + '/' + packages.length + ' · ' + pkg.name;
                driverDownloadStatus.textContent = label;
                log(label, 'info');
                try {
                    const result = await sendDriverRequest('download', {
                        model, category: pkg.windows, package_id: pkg.id, directory, credentials, install,
                    }, (line, level) => {
                        const progress = /^下载进度 (100|[0-9]{1,2})%（(\d+) \/ (\d+) 字节）$/.exec(line);
                        if (progress) {
                            const percent = Number(progress[1]);
                            driverDownloadProgress.value = (completed * 100 + percent) / packages.length;
                            driverDownloadStatus.textContent = label + ' · ' + percent + '% · '
                                + formatSize(Number(progress[2])) + ' / ' + formatSize(Number(progress[3]));
                            return;
                        }
                        driverDownloadStatus.textContent = label;
                        log(line, level);
                    });
                    reboot ||= Boolean(result.data?.reboot_required);
                    if (result.success) succeeded++;
                    log(result.message || '驱动操作失败', result.success ? 'success' : 'error');
                    if (result.error_code === 'ADLINK_LOGIN_FAILED' || result.error_code === 'PERMISSION_DENIED') {
                        completed++;
                        break;
                    }
                } catch (error) {
                    log(errorMessage(error), 'error');
                }
                completed++;
                driverDownloadProgress.value = completed * 100 / packages.length;
            }
        } finally {
            credentials.password = '';
        }
        const skipped = packages.length - completed;
        const summary = (install ? '下载安装' : '下载') + '结束 · ' + succeeded + ' 个完成，' + (completed - succeeded) + ' 个未完成';
        const message = summary + (skipped ? '，' + skipped + ' 个未处理。' : '。');
        if (planUpdate) {
            planUpdate.result = { success: succeeded === packages.length, message, data: { reboot_required: reboot, partial: succeeded > 0 && succeeded < packages.length } };
        }
        return message + (reboot ? ' 请在合适的时间手动重启。' : '');
    });
    if (planUpdate?.result) onlineDialog.close();
});

bindDriverDirectory('browse-driver-backup', driverBackupPath, driverBackupStatus);
element('driver-backup-form').addEventListener('submit', event => {
    event.preventDefault();
    const directory = driverBackupPath.value.trim();
    if (driverBusy || !directory) return;
    const names = selectedIds(backupList);
    if (names.length === 0) return;
    runDriverRequest(driverBackupStatus, element('driver-backup-log'),
        '正在备份驱动…', 'backup', { backup_path: directory, inf_names: names });
});

const driverInstallPath = element<HTMLInputElement>('driver-install-path');
const driverInstallStatus = element('driver-install-status');
bindDriverDirectory('browse-driver-install', driverInstallPath, driverInstallStatus);
element('driver-install-form').addEventListener('submit', async event => {
    event.preventDefault();
    const directory = driverInstallPath.value.trim();
    if (directory && await confirmOperation('将从该目录安装 INF 驱动。确认继续？')) {
        runDriverRequest(driverInstallStatus, element('driver-install-log'),
            '正在导入驱动…', 'update', { mode: 'offline', directory });
    }
});

const driverPackagesStatus = element('driver-packages-status');
bindDriverDirectory('browse-driver-packages', driverPackagesPath, driverPackagesStatus);
element('driver-packages-form').addEventListener('submit', async event => {
    event.preventDefault();
    const directory = driverPackagesPath.value.trim();
    if (await confirmOperation('将批量安装 ' + (directory || '默认下载目录') + ' 中的驱动包。确认继续？')) {
        runDriverRequest(driverPackagesStatus, element('driver-packages-log'),
            '正在安装离线驱动包…', 'install-packages', { directory: directory || null });
    }
});

export function loadDriverCatalog() {
    if (!driverCatalog) queryDriverCatalog();
}
