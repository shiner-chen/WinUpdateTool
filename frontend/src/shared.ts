export type Disableable = HTMLButtonElement | HTMLInputElement | HTMLSelectElement;
export type LogLevel = 'info' | 'warning' | 'success' | 'error';
export type ApiResponse<T> = { success: boolean; message: string; data: T; error_code?: string };
type OperationEvent<T> = { type: 'log'; message: string } | { type: 'result'; result: ApiResponse<T> };

export function element<T extends HTMLElement = HTMLElement>(id: string): T {
    const target = document.getElementById(id);
    if (!target) throw new Error('页面元素不存在：' + id);
    return target as T;
}

let confirmationPending = false;

export function confirmOperation(message: string): Promise<boolean> {
    const dialog = element<HTMLDialogElement>('operation-confirmation');
    if (confirmationPending) return Promise.resolve(false);

    element('operation-confirmation-message').textContent = message;
    dialog.returnValue = '';
    dialog.showModal();
    confirmationPending = true;
    return new Promise(resolve => {
        dialog.addEventListener('close', () => {
            confirmationPending = false;
            resolve(dialog.returnValue === 'confirm');
        }, { once: true });
    });
}

export function errorMessage(error: unknown): string {
    return error instanceof Error ? error.message : String(error);
}

export async function queryStatus<T>(path: string): Promise<ApiResponse<T>> {
    const response = await fetch('/api/v1/' + path, { cache: 'no-store' });
    const result = await response.json() as ApiResponse<T>;
    if (!response.ok || !result.success || result.data == null) {
        throw new Error(result.message || '查询失败');
    }
    return result;
}

declare global {
    interface Window {
        __TAURI__?: { core?: { invoke<T>(command: string, args: object): Promise<T> } };
    }
}

export async function chooseDirectory(currentDirectory: string): Promise<string | null> {
    const params = { currentDirectory };
    if (window.__TAURI__?.core) {
        return window.__TAURI__.core.invoke<string | null>('browse_patch_directory', params);
    }
    const response = await fetch('/api/v1/patches/browse-directory', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(params)
    });
    const result = await response.json() as ApiResponse<{ directory: string | null }>;
    if (!response.ok || !result.success) {
        throw new Error(result.message || 'HTTP ' + response.status);
    }
    return result.data.directory;
}

export async function readOperation<T>(response: Response, onLog: (message: string, level: LogLevel) => void): Promise<ApiResponse<T>> {
    if (!response.headers.get('content-type')?.includes('application/x-ndjson')) {
        return response.json();
    }
    if (!response.body) throw new Error('无法读取操作结果');
    const reader = response.body.getReader();
    const decoder = new TextDecoder();
    let buffer = '';
    let result: ApiResponse<T> | undefined;

    function handleEvent(line: string) {
        if (!line.trim()) return;
        const event = JSON.parse(line) as OperationEvent<T>;
        if (event.type === 'log') {
            const type = event.message.includes('[ERROR]') ? 'error'
                : event.message.includes('[WARN]') ? 'warning'
                : event.message.includes('[OK]') ? 'success' : 'info';
            onLog(event.message, type);
        }
        if (event.type === 'result') result = event.result;
    }

    try {
        while (true) {
            const { done, value } = await reader.read();
            buffer += decoder.decode(value, { stream: !done });
            const lines = buffer.split('\n');
            buffer = lines.pop() ?? '';
            lines.forEach(handleEvent);
            if (done) break;
        }
        handleEvent(buffer);
    } finally {
        reader.releaseLock();
    }
    if (!result) throw new Error('连接中断，未收到操作结果。请刷新状态确认当前设置。');
    return result;
}

export async function sendJson<T>(path: string, method: 'PUT' | 'POST', data: unknown): Promise<T> {
    const response = await fetch('/api/v1/' + path, {
        method,
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(data),
    });
    const result = await response.json() as ApiResponse<T>;
    if (!response.ok || !result.success) throw new Error(result.message || '保存失败');
    return result.data;
}

export function downloadText(filename: string, text: string, type: string) {
    const url = URL.createObjectURL(new Blob([text], { type }));
    const link = document.createElement('a');
    link.href = url;
    link.download = filename;
    link.click();
    window.setTimeout(() => URL.revokeObjectURL(url), 10_000);
}
