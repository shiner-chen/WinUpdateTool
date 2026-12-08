import { downloadText, element, errorMessage, queryStatus } from './shared.ts';
import type { ApiResponse } from './shared.ts';
import { planTaskView, setOptimizationPlan, taskUnavailable } from './optimization.ts';

type Plan = { tasks: string[] };

const choices = [...document.querySelectorAll<HTMLInputElement>('#config [data-plan-task]')];
const dashboard = element('dashboard-plan-list');
const status = element('plan-save-status');
const fileInput = element<HTMLInputElement>('plan-file');
const saveButton = document.querySelector<HTMLButtonElement>('[data-action="plan-save"]');

function updateChoiceAvailability() {
    for (const choice of choices) {
        choice.disabled = !choice.checked && Boolean(taskUnavailable(choice.dataset.planTask ?? ''));
    }
}

for (const choice of choices) choice.addEventListener('change', updateChoiceAvailability);

function renderPlan(tasks: readonly string[], loaded = true) {
    const selected = new Set(tasks);
    const entries: { id: string; name: string }[] = [];
    const rows = choices.filter(choice => selected.has(choice.dataset.planTask ?? ''))
        .map(choice => {
            const row = choice.closest('.task-item');
            if (!row) throw new Error('无法读取计划任务');

            const wrapper = document.createElement('div');
            wrapper.className = 'plan-task';
            const item = document.createElement('div');
            item.className = 'task-item';
            const checkbox = document.createElement('input');
            checkbox.type = 'checkbox';
            checkbox.className = 'task-checkbox';
            checkbox.checked = true;
            checkbox.disabled = true;
            const id = choice.dataset.planTask ?? '';
            const name = row.querySelector('h4')?.textContent?.trim() || id;
            const entry = { id, name };
            entries.push(entry);
            const view = planTaskView(entry);
            checkbox.setAttribute('aria-label', name);
            const info = row.querySelector('.task-info');
            if (info) {
                const copy = info.cloneNode(true) as HTMLElement;
                const heading = copy.querySelector('h4');
                if (heading) heading.textContent = name;
                copy.querySelector('a')?.remove();
                copy.append(view.reason);
                item.append(checkbox, copy);
            }
            item.append(view.badge);
            wrapper.append(item, view.logs);
            return wrapper;
        });

    setOptimizationPlan(entries, loaded);
    if (!rows.length) {
        const empty = document.createElement('p');
        empty.className = 'patch-status';
        empty.textContent = '当前计划未启用任何任务。';
        dashboard.replaceChildren(empty);
        return;
    }
    dashboard.replaceChildren(...rows);
}

function selectedTasks() {
    return choices.flatMap(choice => choice.checked && choice.dataset.planTask ? [choice.dataset.planTask] : []);
}

export async function loadPlan() {
    if (saveButton) saveButton.disabled = true;
    for (const choice of choices) choice.disabled = true;
    renderPlan(selectedTasks(), false);
    try {
        const { data } = await queryStatus<{ plan: Plan | null }>('plan');
        if (data.plan) {
            const selected = new Set(data.plan.tasks);
            for (const choice of choices) choice.checked = selected.has(choice.dataset.planTask ?? '');
        }
        renderPlan(selectedTasks());
    } catch (error) {
        status.textContent = '读取执行计划失败。' + errorMessage(error);
    } finally {
        updateChoiceAvailability();
        if (saveButton) saveButton.disabled = false;
    }
}

export async function savePlan() {
    if (!saveButton || saveButton.disabled) return;
    const tasks = selectedTasks();
    saveButton.disabled = true;
    status.textContent = '正在保存执行计划…';
    try {
        const response = await fetch('/api/v1/plan', {
            method: 'PUT',
            headers: {'Content-Type': 'application/json'},
            body: JSON.stringify({tasks}),
        });
        const result = await response.json() as ApiResponse<unknown>;
        if (!response.ok || !result.success) throw new Error(result.message || '无法保存执行计划');
        renderPlan(tasks);
        status.textContent = '执行计划已保存，仪表盘已更新。';
    } catch (error) {
        status.textContent = '保存执行计划失败。' + errorMessage(error);
    } finally {
        saveButton.disabled = false;
    }
}

export function exportPlan() {
    if (saveButton?.disabled) return;
    downloadText('adlink-execution-plan.json', JSON.stringify({ tasks: selectedTasks() }, null, 2) + '\n', 'application/json');
    status.textContent = '已导出编辑器中的计划。';
}

export function importPlan() {
    if (!saveButton?.disabled) fileInput.click();
}

fileInput.addEventListener('change', async () => {
    const file = fileInput.files?.[0];
    fileInput.value = '';
    if (!file || saveButton?.disabled) return;
    try {
        if (file.size > 32_768) throw new Error('计划文件过大');
        const plan = JSON.parse((await file.text()).replace(/^\uFEFF/, '')) as Partial<Plan> | null;
        const known = new Set(choices.map(choice => choice.dataset.planTask));
        if (!plan || !Array.isArray(plan.tasks) || new Set(plan.tasks).size !== plan.tasks.length ||
            plan.tasks.some(id => typeof id !== 'string' || (id !== 'patch_backup' && !known.has(id)))) {
            throw new Error('任务列表无效，或包含未知或重复的任务');
        }
        if (saveButton?.disabled) return;
        for (const choice of choices) choice.checked = plan.tasks.includes(choice.dataset.planTask ?? '');
        updateChoiceAvailability();
        const skipped = plan.tasks.includes('patch_backup') ? ' 已跳过旧计划中的补丁备份。' : '';
        status.textContent = '已载入 ' + selectedTasks().length + ' 项。' + skipped + ' 点击「保存计划」后生效。';
    } catch (error) {
        status.textContent = '导入失败。' + errorMessage(error);
    }
});
