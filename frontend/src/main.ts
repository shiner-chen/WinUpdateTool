import { element } from './shared.ts';
import { loadPlan, savePlan } from './plan.ts';
import { executeSelected, startOptimization } from './optimization.ts';
import { loadDriverCatalog } from './drivers.ts';
import { bindDashboardRefresh, refreshDashboard } from './dashboard.ts';
import { changePowerSetting, refreshPowerStatus, rollback } from './power.ts';
import { loadPatches, installSelectedPatches } from './patches.ts';
import { selectAll, clearAll, saveConfig, resetConfig, exportPlan, importPlan } from './prototype.ts';
import './diagnostic/main.tsx';
import { setMonitorActive } from './monitor/MonitorPage.tsx';

const titles = {
    dashboard: '仪表盘',
    functions: '功能分区',
    driver: '驱动管理',
    power: '电源管理',
    patches: '系统补丁',
    diagnostic: '故障诊断',
    monitor: '系统监测',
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
        if (page === 'driver') loadDriverCatalog();
        if (page === 'dashboard') {
            void refreshDashboard();
            void refreshPowerStatus();
        }
        if (page === 'diagnostic') window.dispatchEvent(new Event('diagnostic-open'));
    });
}

const actions: Record<string, () => void> = {
    'optimize': () => { void startOptimization(); },
    'execute-selected': () => { void executeSelected(); },
    'select-all': () => { void selectAll(); },
    'clear-all': () => { void clearAll(); },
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

const tabs = document.querySelectorAll<HTMLButtonElement>('.tab-btn[data-tab]');
for (const tab of tabs) {
    tab.addEventListener('click', () => {
        for (const button of tabs) button.classList.toggle('active', button === tab);
        for (const pane of document.querySelectorAll('.tab-pane')) pane.classList.toggle('active', pane.id === tab.dataset.tab);
    });
}

bindDashboardRefresh(refreshPowerStatus);
void refreshPowerStatus();
void refreshDashboard();
void loadPlan();
