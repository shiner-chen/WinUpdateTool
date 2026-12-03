import { element, errorMessage, queryStatus } from './shared.ts';
import type { ApiResponse } from './shared.ts';

type Driver = { name: string; provider?: string; version?: string; inf_name?: string };
export type Patch = { update_id?: string; kb_id?: string; title: string; install_date?: string; size_mb?: number };
type Summary = { text: string; tone: 'info' | 'warning' | 'success'; symbol: string };

export function setDashboardRefreshing(card: string, refreshing: boolean) {
    const button = element<HTMLButtonElement>('dashboard-' + card + '-retry');
    button.setAttribute('aria-disabled', String(refreshing));
}

function dashboardQuery<T>(card: 'drivers' | 'patches', path: string, loading: string, summarize: (data: T) => Summary) {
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

export function refreshDashboard() {
    return Promise.allSettled([queryDriverInventory(), queryAvailablePatches()]);
}

export const powerCards = ['plan', 'usb', 'sleep', 'hibernate'] as const;

export function bindDashboardRefresh(refreshPowerStatus: () => Promise<void>) {
    const retries = {
        drivers: queryDriverInventory,
        patches: queryAvailablePatches,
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
