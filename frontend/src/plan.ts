import { element, errorMessage, queryStatus } from './shared.ts';
import type { ApiResponse } from './shared.ts';
import { setOptimizationPlan, taskUnavailable } from './optimization.ts';

type Plan = { tasks: string[] };

const choices = [...document.querySelectorAll<HTMLInputElement>('#config [data-plan-task]')];
const dashboard = element('dashboard-plan-list');
const status = element('plan-save-status');
const saveButton = document.querySelector<HTMLButtonElement>('[data-action="plan-save"]');

for (const choice of choices) {
    const reason = taskUnavailable(choice.dataset.planTask ?? '');
    const info = choice.closest('.task-item')?.querySelector('.task-info');
    if (!reason || !info) continue;
    const note = document.createElement('p');
    note.textContent = reason;
    info.append(note);
}

function renderPlan(tasks: readonly string[], loaded = true) {
    const selected = new Set(tasks);
    const entries: { id: string; name: string }[] = [];
    const rows = choices.filter(choice => selected.has(choice.dataset.planTask ?? ''))
        .map(choice => {
            const row = choice.closest('.task-item');
            if (!row) throw new Error('无法读取计划任务');

            const item = document.createElement('div');
            item.className = 'task-item';
            const checkbox = document.createElement('input');
            checkbox.type = 'checkbox';
            checkbox.className = 'task-checkbox';
            checkbox.checked = true;
            checkbox.disabled = true;
            const id = choice.dataset.planTask ?? '';
            const name = row.querySelector('h4')?.textContent?.trim() || id;
            entries.push({ id, name });
            checkbox.setAttribute('aria-label', name);
            const info = row.querySelector('.task-info');
            if (info) item.append(checkbox, info.cloneNode(true));
            return item;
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
        for (const choice of choices) choice.disabled = false;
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
