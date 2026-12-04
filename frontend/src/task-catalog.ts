import { element } from './shared.ts';
import { executeSelected, isTaskRunning, taskUnavailable } from './optimization.ts';

const planCatalog = element('plan-task-catalog');
const functionCatalog = element('function-task-catalog');
const planChoices = [...planCatalog.querySelectorAll<HTMLInputElement>('[data-plan-task]')];
const workspace = element('functions');

function prepareChoice(input: HTMLInputElement) {
    const id = input.dataset.planTask ?? '';
    const row = input.closest('.task-item');
    const heading = row?.querySelector('h4');
    if (!row || !heading) return;
    row.classList.add('task-option');
    input.id = 'plan-task-' + id;
    const label = document.createElement('label');
    label.htmlFor = input.id;
    label.textContent = heading.textContent;
    heading.replaceChildren(label);
    const reason = taskUnavailable(id);
    if (!reason) return;

    const note = document.createElement('p');
    note.textContent = reason;
    heading.parentElement?.append(note);
    const page = id === 'driver_update' ? 'driver' : id === 'collect_bsod' ? 'diagnostic' : undefined;
    if (page) {
        const link = document.createElement('a');
        link.href = '#' + page;
        link.dataset.taskPage = page;
        link.textContent = page === 'driver' ? '前往驱动管理' : '前往故障诊断';
        heading.parentElement?.append(link);
    }
}

for (const input of planChoices) prepareChoice(input);
functionCatalog.replaceChildren(...[...planCatalog.children].map(node => node.cloneNode(true)));

for (const link of document.querySelectorAll<HTMLAnchorElement>('a[data-task-page]')) {
    link.addEventListener('click', event => {
        event.preventDefault();
        const target = document.querySelector<HTMLElement>('.nav-item[data-page="' + link.dataset.taskPage + '"]');
        target?.click();
        element('page-title').focus();
    });
}

const functionChoices = [...functionCatalog.querySelectorAll<HTMLInputElement>('[data-plan-task]')];
for (const input of functionChoices) {
    const id = input.dataset.planTask ?? '';
    input.dataset.functionTask = id;
    delete input.dataset.planTask;
    input.checked = false;
    input.defaultChecked = false;
    input.id = 'function-task-' + id;
    const label = input.closest('.task-item')?.querySelector('label');
    if (label) label.htmlFor = input.id;
    input.addEventListener('change', updateSelection);
}

for (const catalog of [planCatalog, functionCatalog]) {
    const tabs = [...catalog.querySelectorAll<HTMLButtonElement>('.tab-btn[data-tab]')];
    const panels = [...catalog.querySelectorAll<HTMLElement>('.tab-pane')];
    const prefix = catalog === planCatalog ? 'plan-' : 'function-';
    for (const panel of panels) panel.id = prefix + panel.id;
    const activate = (selected: HTMLButtonElement) => {
        for (const tab of tabs) {
            tab.classList.toggle('active', tab === selected);
            tab.setAttribute('aria-pressed', String(tab === selected));
        }
        for (const panel of panels) panel.classList.toggle('active', panel.id === prefix + selected.dataset.tab);
    };
    for (const tab of tabs) {
        tab.type = 'button';
        tab.dataset.category = tab.dataset.tab;
        tab.setAttribute('aria-controls', prefix + tab.dataset.tab);
        tab.addEventListener('click', () => activate(tab));
    }
    if (tabs[0]) activate(tabs[0]);
}

const execute = element<HTMLButtonElement>('execute-task-selection');
const clear = element<HTMLButtonElement>('clear-task-selection');
const summary = element('selected-tasks-count');
const details = element<HTMLDetailsElement>('selected-tasks');
const list = element('selected-tasks-list');

function selection() {
    return functionChoices.filter(input => input.checked).map(input => ({
        id: input.dataset.functionTask ?? '',
        name: input.closest('.task-item')?.querySelector('label')?.textContent?.trim() ?? '',
    }));
}

function updateSelection() {
    const entries = selection();
    const running = isTaskRunning();
    for (const input of functionChoices) {
        input.disabled = running || Boolean(taskUnavailable(input.dataset.functionTask ?? ''));
    }
    summary.textContent = '已选 ' + entries.length + ' 项';
    list.replaceChildren(...entries.map(entry => {
        const item = document.createElement('li');
        item.textContent = entry.name;
        return item;
    }));
    clear.disabled = running || entries.length === 0;
    execute.disabled = clear.disabled;
    execute.textContent = entries.length ? '执行 ' + entries.length + ' 项' : '执行所选任务';
    if (!entries.length) details.open = false;
}

function clearSelection() {
    for (const input of functionChoices) input.checked = false;
    updateSelection();
}

clear.addEventListener('click', clearSelection);
execute.addEventListener('click', async () => {
    const selected = selection();
    const log = element('functions-log');
    const completed = await executeSelected(selected);
    if (!completed) return;
    clearSelection();
    if (workspace.classList.contains('active')) {
        log.scrollIntoView({ block: 'nearest' });
        log.focus({ preventScroll: true });
    }
});
document.addEventListener('task-running-changed', updateSelection);
updateSelection();
