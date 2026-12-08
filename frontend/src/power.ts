import { confirmOperation, element, errorMessage, queryStatus, readOperation } from './shared.ts';
import type { LogLevel } from './shared.ts';
import { powerCards, setDashboardRefreshing } from './dashboard.ts';

type PowerStatus = {
    power_plan?: string;
    power_plan_raw?: string;
    usb_selective_suspend?: string;
    usb_redirection_policy?: string;
    sleep?: { standby?: number; standby_disabled?: boolean; hibernate?: number; hibernate_disabled?: boolean };
    usb_device_power_management?: { total_devices: number; disabled_count: number };
};

// 电源管理功能
function addPowerLog(message: string, type: LogLevel = 'info') {
    const container = element('power-operation-log');
    const entry = document.createElement('div');
    entry.className = 'log-entry ' + type;
    entry.textContent = message;
    container.appendChild(entry);
    container.scrollTop = container.scrollHeight;
}

let powerOperationRunning = false;
export async function changePowerSetting(endpoint: string, label: string, body?: { mode: string } | { action: string }) {
    if (powerOperationRunning) return;
    powerOperationRunning = true;
    const buttons = document.querySelectorAll<HTMLButtonElement>('[data-power-action]');
    buttons.forEach(button => { button.disabled = true; });
    const status = element('power-operation-status');
    status.textContent = '正在' + label + '…';
    addPowerLog(status.textContent);

    try {
        const headers: Record<string, string> = { Accept: 'application/x-ndjson' };
        const options: RequestInit = { method: body ? 'PUT' : 'POST', headers };
        if (body) {
            headers['Content-Type'] = 'application/json';
            options.body = JSON.stringify(body);
        }
        const response = await fetch('/api/v1/power/' + endpoint, options);
        const result = await readOperation(response, addPowerLog);
        status.textContent = result.message || (result.success ? '操作完成' : '操作失败');
        addPowerLog(status.textContent, response.ok && result.success ? 'success' : 'error');
    } catch (error) {
        status.textContent = errorMessage(error) || '电源操作失败';
        addPowerLog(status.textContent, 'error');
    } finally {
        await powerStatusRequest;
        await refreshPowerStatus();
        powerOperationRunning = false;
        buttons.forEach(button => { button.disabled = false; });
    }
}

function updatePowerStatusFields(field: string, value: string) {
    document.querySelectorAll('[data-power-status="' + field + '"]').forEach(element => {
        element.textContent = value;
    });
}

function renderPowerChoices(states: Record<string, string | undefined>) {
    document.querySelectorAll<HTMLButtonElement>('#power [data-power-choice]').forEach(button => {
        const selected = Boolean(button.dataset.powerChoice && states[button.dataset.powerChoice] === button.dataset.powerValue);
        button.setAttribute('aria-pressed', String(selected));
    });
}

function renderPowerStatus(data: PowerStatus) {
    const modes: Record<string, string> = {
        high_performance: '高性能',
        balanced: '平衡',
        power_saver: '节能'
    };
    const rawName = data.power_plan_raw?.match(/\(([^)]+)\)\s*$/)?.[1];
    const usb: Record<string, string> = { enabled: '已启用', disabled: '已禁用' };
    const timeoutState = (seconds?: number, disabled?: boolean) => {
        if (disabled === true || seconds === 0) return 'disabled';
        if (typeof seconds === 'number' && Number.isInteger(seconds) && seconds > 0) return 'enabled';
        return 'unknown';
    };
    const standby = timeoutState(data.sleep?.standby, data.sleep?.standby_disabled);
    const hibernate = timeoutState(data.sleep?.hibernate, data.sleep?.hibernate_disabled);
    const displayTimeout = (seconds: number | undefined, state: string) => state === 'enabled' ? seconds + ' 秒后' : usb[state] || '未知';

    updatePowerStatusFields('plan', modes[data.power_plan ?? ''] || rawName || '未知');
    updatePowerStatusFields('usb', usb[data.usb_selective_suspend ?? ''] || '未知');
    const policies: Record<string, string> = { disabled: '已禁用', configured: '已配置', not_configured: '未配置' };
    updatePowerStatusFields('usb-redirection', policies[data.usb_redirection_policy ?? ''] || '未知');
    updatePowerStatusFields('sleep', displayTimeout(data.sleep?.standby, standby));
    updatePowerStatusFields('hibernate', displayTimeout(data.sleep?.hibernate, hibernate));
    renderPowerChoices({
        plan: data.power_plan,
        usb: data.usb_selective_suspend,
        'usb-redirection': data.usb_redirection_policy,
        sleep: standby === hibernate ? standby : 'unknown'
    });

    const devicePower = data.usb_device_power_management;
    let deviceStatus = '未知';
    if (devicePower?.total_devices === 0) {
        deviceStatus = '未检测到支持电源管理的 USB 设备';
    } else if (devicePower && Number.isInteger(devicePower.disabled_count)) {
        deviceStatus = devicePower.disabled_count + ' / ' + devicePower.total_devices + ' 个设备已禁用节能';
    }
    updatePowerStatusFields('usb-devices', deviceStatus);
}

let powerStatusRequest: Promise<void> | undefined;
export function refreshPowerStatus() {
    if (!powerStatusRequest) {
        powerStatusRequest = loadPowerStatus().finally(() => { powerStatusRequest = undefined; });
    }
    return powerStatusRequest;
}

async function loadPowerStatus() {
    const button = element<HTMLButtonElement>('refresh-power-status');
    if (button.disabled) return;
    button.disabled = true;
    for (const card of powerCards) {
        setDashboardRefreshing(card, true);
        element('dashboard-' + card + '-status').textContent = '读取中…';
    }
    updatePowerStatusFields('message', '正在读取本机电源状态…');
    try {
        const result = await queryStatus<PowerStatus>('system/status');
        renderPowerStatus(result.data);
        updatePowerStatusFields('message', '已读取本机电源状态');
    } catch (error) {
        renderPowerChoices({});
        for (const field of ['plan', 'usb', 'sleep', 'hibernate', 'usb-devices', 'usb-redirection']) {
            updatePowerStatusFields(field, '读取失败');
        }
        updatePowerStatusFields('message', '读取电源状态失败。' + errorMessage(error));
    } finally {
        button.disabled = false;
        for (const card of powerCards) setDashboardRefreshing(card, false);
    }
}

export async function rollback() {
    if (await confirmOperation('确定要恢复预设电源和 USB 设置吗？')) {
        changePowerSetting('rollback', '回滚电源设置');
    }
}
