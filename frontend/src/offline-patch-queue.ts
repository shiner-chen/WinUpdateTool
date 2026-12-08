import { queryStatus } from './shared.ts';

export type PatchStatus = { title?: string; status: string; code?: string; message?: string };
export type PlanOutcome = { id: string; state: 'success' | 'warning' | 'error' | 'skipped'; reason: string };
export type SavedPlanRun = {
    entries: { id: string; name: string }[];
    index: number;
    outcomes: PlanOutcome[];
};
export type OfflinePatchQueue = {
    waiting: boolean;
    wait_reason: 'windows_pending' | 'same_boot' | null;
    remaining: number;
    patches: PatchStatus[];
    plan_run: SavedPlanRun | null;
};

export function offlinePatchWaitMessage(queue: OfflinePatchQueue) {
    if (queue.wait_reason === 'windows_pending') {
        return 'Windows 仍有更新等待重启。请在 Windows 更新中查看状态，若有「更新并重启」，请选择该项。';
    }
    return '请手动重启 Windows 后继续。';
}

export async function refreshOfflinePatchQueue() {
    const { data } = await queryStatus<{ queue: OfflinePatchQueue | null }>('patches/offline-queue');
    document.dispatchEvent(new CustomEvent('offline-patch-queue', { detail: data.queue }));
    return data.queue;
}
