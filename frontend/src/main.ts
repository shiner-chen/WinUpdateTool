import { element, queryStatus } from './shared.ts';
import { exportPlan, importPlan, loadPlan, savePlan } from './plan.ts';
import { startOptimization } from './optimization.ts';
import './task-catalog.ts';
import { loadDriverCatalog } from './drivers.ts';
import { bindDashboardRefresh, refreshDashboard } from './dashboard.ts';
import { changePowerSetting, refreshPowerStatus, rollback } from './power.ts';
import { loadPatches, installSelectedPatches } from './patches.ts';
import { loadDirectories, loadHistory, resetConfig, saveConfig } from './settings.ts';
import { refreshOfflinePatchQueue } from './offline-patch-queue.ts';
import './diagnostic/main.tsx';
import './health/main.tsx';
import { setStressActive } from './stress/StressPage.tsx';
import { setMonitorActive } from './monitor/MonitorPage.tsx';
import { mountMonitorOverlay } from './monitor/MonitorOverlay.tsx';

const overlay = document.getElementById('monitor-overlay-root');
if (overlay) mountMonitorOverlay(overlay);
else startApplication();

function startApplication() {
    const titles = {
        dashboard: '仪表盘',
        functions: '自选任务',
        driver: '驱动管理',
        power: '电源管理',
        patches: '系统补丁',
        diagnostic: '故障诊断',
        monitor: '系统监测',
        health: '健康检查',
        stress: '压力测试',
        config: '高级配置',
    };

    const navigation = document.querySelectorAll<HTMLElement>('.nav-item[data-page]');
    for (const item of navigation) {
        item.addEventListener('click', event => {
            event.preventDefault();
            const page = item.dataset.page as keyof typeof titles;
            if (!Object.hasOwn(titles, page)) return;
            for (const link of navigation) link.classList.toggle('active', link === item);
            for (const panel of document.querySelectorAll('.page')) panel.classList.toggle('active', panel.id === page);
            element('page-title').textContent = titles[page];
            setMonitorActive(page === 'monitor');
            setStressActive(page === 'stress');
            if (page === 'driver') loadDriverCatalog();
            if (page === 'config') void loadHistory();
            if (page === 'dashboard') {
                void refreshDashboard();
                void refreshPowerStatus();
            }
            if (page === 'health') window.dispatchEvent(new Event('health-open'));
            if (page === 'diagnostic') window.dispatchEvent(new Event('diagnostic-open'));
        });
    }

    const actions: Record<string, () => void> = {
        'optimize': () => { void startOptimization(); },
        'power-high': () => { void changePowerSetting('mode', '切换到高性能模式', {mode: 'high_performance'}); },
        'power-balanced': () => { void changePowerSetting('mode', '切换到平衡模式', {mode: 'balanced'}); },
        'power-saver': () => { void changePowerSetting('mode', '切换到节能模式', {mode: 'power_saver'}); },
        'usb-disable': () => { void changePowerSetting('usb-selective-suspend', '禁用 USB 节能', {action: 'disable'}); },
        'usb-enable': () => { void changePowerSetting('usb-selective-suspend', '启用 USB 节能', {action: 'enable'}); },
        'power-refresh': () => { void refreshPowerStatus(); },
        'redirect-disable': () => { void changePowerSetting('usb-redirection', '禁用 USB 重定向', {action: 'disable'}); },
        'redirect-enable': () => { void changePowerSetting('usb-redirection', '恢复 USB 重定向策略', {action: 'enable'}); },
        'sleep-disable': () => { void changePowerSetting('sleep', '禁用自动睡眠和休眠', {action: 'disable'}); },
        'sleep-enable': () => { void changePowerSetting('sleep', '启用自动睡眠和休眠', {action: 'enable'}); },
        'power-rollback': () => { void rollback(); },
        'patch-available': () => { void loadPatches('available'); },
        'patch-installed': () => { void loadPatches('installed'); },
        'patch-install-selected': () => { void installSelectedPatches(); },
        'config-save': () => { void saveConfig(); },
        'config-reset': () => { void resetConfig(); },
        'plan-save': () => { void savePlan(); },
        'plan-export': () => { void exportPlan(); },
        'plan-import': () => { void importPlan(); },
    };

    for (const control of document.querySelectorAll<HTMLButtonElement>('button[data-action]')) {
        const action = actions[control.dataset.action ?? ''];
        if (action) control.addEventListener('click', action);
    }

    async function loadHeaderInfo() {
        const model = element('header-model');
        const windows = element('header-windows');
        try {
            const { data } = await queryStatus<{ machine?: { model?: string; windows?: string } }>('diagnostic/overview');
            if (!data.machine) throw new Error('系统概况不可用');
            model.textContent = data.machine.model?.trim() || '型号未知';
            windows.textContent = data.machine.windows?.trim() || '系统版本未知';
        } catch {
            model.textContent = '型号读取失败';
            windows.textContent = '系统版本读取失败';
        }
    }

    const headerClock = element<HTMLTimeElement>('header-clock');
    const clockFormat = new Intl.DateTimeFormat('sv-SE', {
        year: 'numeric', month: '2-digit', day: '2-digit',
        hour: '2-digit', minute: '2-digit', hourCycle: 'h23',
    });
    function updateHeaderClock() {
        const now = new Date();
        const label = clockFormat.format(now);
        if (headerClock.textContent !== label) {
            headerClock.textContent = label;
            headerClock.dateTime = now.toISOString();
        }
    }

    updateHeaderClock();
    window.setInterval(updateHeaderClock, 1_000);
    void loadHeaderInfo();

    bindDashboardRefresh(refreshPowerStatus);
    void refreshPowerStatus();
    void refreshDashboard();
    void loadPlan();
    void loadDirectories();
    void refreshOfflinePatchQueue().catch(error => {
        const status = element('offline-patch-queue-status');
        status.textContent = '读取离线补丁进度失败。' + (error instanceof Error ? error.message : String(error));
        status.hidden = false;
    });
}
