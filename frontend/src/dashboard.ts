import { element, errorMessage, queryStatus } from './shared.ts';
import type { ApiResponse } from './shared.ts';

type Driver = { name: string; provider?: string; version?: string; inf_name?: string };
export type Patch = { update_id?: string; kb_id?: string; title: string; install_date?: string; size_mb?: number };
type Summary = { text: string; tone: 'info' | 'warning' | 'success'; symbol: string };

export function setDashboardRefreshing(card: string, refreshing: boolean) {
    const button = element<HTMLButtonElement>('dashboard-' + card + '-retry');
    button.setAttribute('aria-disabled', String(refreshing));
}

function dashboardQuery<T>(card: string, path: string, loading: string, summarize: (data: T) => Summary) {
    let pending: Promise<ApiResponse<T>> | undefined;
    return () => {
        if (pending) return pending;

        const status = element('dashboard-' + card + '-status');
        const icon = element('dashboard-' + card + '-icon');
        function render({text, tone, symbol}: Summary) {
            status.textContent = text;
            icon.className = 'status-icon ' + tone;
            icon.textContent = symbol;
        }

        status.removeAttribute('title');
        render({text: loading, tone: 'info', symbol: 'ℹ'});
        setDashboardRefreshing(card, true);
        pending = queryStatus<T>(path).then(result => {
            render(summarize(result.data));
            return result;
        }).catch((error: unknown) => {
            render({text: '查询失败', tone: 'warning', symbol: '⚠'});
            status.title = errorMessage(error);
            throw error;
        }).finally(() => {
            pending = undefined;
            setDashboardRefreshing(card, false);
        });
        return pending;
    };
}

export const queryDriverInventory = dashboardQuery<{ drivers: Driver[] }>(
    'drivers', 'drivers/list', '正在读取…',
    data => ({text: data.drivers.length + ' 条设备记录', tone: 'info', symbol: 'ℹ'}),
);

export const queryAvailablePatches = dashboardQuery<{ patches: Patch[] }>(
    'patches', 'patches/available', '正在查询…',
    data => data.patches.length > 0
        ? {text: data.patches.length + ' 项可用更新', tone: 'warning', symbol: '⚠'}
        : {text: '暂无可用更新', tone: 'success', symbol: '✓'},
);

const enabled: Summary = {text: '已开启', tone: 'success', symbol: '✓'};
const disabled: Summary = {text: '已关闭', tone: 'warning', symbol: '⚠'};
const unknown: Summary = {text: '状态未知', tone: 'info', symbol: 'ℹ'};

const settingsQueries = {
    firewall: dashboardQuery<{ profiles: { enabled: boolean | null }[] }>(
        'firewall', 'system/firewall', '正在读取…',
        ({ profiles }) => {
            if (!profiles.length) return unknown;
            if (profiles.some(profile => typeof profile.enabled !== 'boolean')) {
                return {text: '部分状态未知', tone: 'warning', symbol: '⚠'};
            }
            const count = profiles.filter(profile => profile.enabled).length;
            if (count === profiles.length) return { ...enabled, text: '全部开启' };
            if (!count) return { ...disabled, text: '全部关闭' };
            return { ...disabled, text: count + '/' + profiles.length + ' 项已开启' };
        },
    ),
    defender: dashboardQuery<{ realtime_enabled: boolean | null }>(
        'defender', 'system/defender', '正在读取…',
        ({ realtime_enabled }) => {
            if (realtime_enabled === true) return enabled;
            if (realtime_enabled === false) return disabled;
            return unknown;
        },
    ),
    'automatic-updates': dashboardQuery<{ policy: string }>(
        'automatic-updates', 'system/automatic-updates', '正在读取…',
        ({ policy }) => {
            switch (policy) {
                case 'enabled': return { ...enabled, text: '策略已开启' };
                case 'disabled': return { ...disabled, text: '策略已关闭' };
                case 'not_configured': return { ...unknown, text: '策略未配置' };
                default: return unknown;
            }
        },
    ),
};

export function refreshDashboardSettings() {
    return Promise.allSettled(Object.values(settingsQueries).map(query => query()));
}

export function refreshDashboard() {
    return Promise.allSettled([queryDriverInventory(), queryAvailablePatches(), refreshDashboardSettings()]);
}

export const powerCards = ['plan', 'usb', 'sleep', 'hibernate'] as const;

export function bindDashboardRefresh(refreshPowerStatus: () => Promise<void>) {
    const retries = {
        drivers: queryDriverInventory,
        patches: queryAvailablePatches,
        ...settingsQueries,
        plan: refreshPowerStatus,
        usb: refreshPowerStatus,
        sleep: refreshPowerStatus,
        hibernate: refreshPowerStatus,
    };
    for (const [card, retry] of Object.entries(retries)) {
        const button = element<HTMLButtonElement>('dashboard-' + card + '-retry');
        button.addEventListener('click', () => {
            if (button.getAttribute('aria-disabled') !== 'true') {
                void retry().catch(() => { /* The card displays the query error. */ });
            }
        });
    }
}
