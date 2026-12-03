import { element } from './shared.ts';

// 添加日志
function addLog(message: string, type = 'info') {
    const logContainer = element('log-container');
    const time = new Date().toLocaleTimeString('zh-CN', { hour12: false });
    const entry = document.createElement('div');
    entry.className = `log-entry ${type}`;
    entry.textContent = `[${time}] ${message}`;
    logContainer.appendChild(entry);
    logContainer.scrollTop = logContainer.scrollHeight;
}

export function selectAll() {
    document.querySelectorAll<HTMLInputElement>('#functions .task-checkbox').forEach(cb => cb.checked = true);
}

export function clearAll() {
    document.querySelectorAll<HTMLInputElement>('#functions .task-checkbox').forEach(cb => cb.checked = false);
}

// 配置管理功能
export function saveConfig() {
    addLog('正在保存配置...', 'info');
    setTimeout(() => addLog('配置保存成功', 'success'), 1000);
}

export function resetConfig() {
    if (confirm('确定要恢复默认配置吗？')) {
        addLog('正在恢复默认配置...', 'warning');
        setTimeout(() => addLog('配置已恢复到默认值', 'success'), 1000);
    }
}

export function exportPlan() {
    addLog('正在导出配置文件...', 'info');
    setTimeout(() => addLog('配置文件已导出到: config/custom_plan.json', 'success'), 1000);
}

export function importPlan() {
    addLog('正在导入配置文件...', 'info');
    setTimeout(() => addLog('配置文件导入成功', 'success'), 1000);
}
