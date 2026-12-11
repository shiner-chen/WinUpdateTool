import { deepEqual, equal } from 'node:assert/strict';
import { test } from 'node:test';
import { estimateMinutes, presetConfig, presetFor } from './config.ts';
import { graphicsSummary } from './labels.ts';

test('presets preserve the approved queue and duration', () => {
    const quick = presetConfig('quick');
    deepEqual(quick.tests, ['cpu', 'ram', 'gpu']);
    equal(estimateMinutes(quick), 15);
    equal(estimateMinutes(presetConfig('standard')), 90);
    equal(estimateMinutes(presetConfig('overnight')), 480);
    equal(quick.gpu.renderer, 'vulkan');
});

test('editing queue, duration or cycles switches to custom', () => {
    const quick = presetConfig('quick');
    equal(presetFor(quick), 'quick');
    equal(presetFor({ ...quick, tests: ['cpu', 'gpu'] }), 'custom');
    equal(presetFor({ ...quick, cycles: 2 }), 'custom');
    equal(presetFor({ ...quick, duration_min: 60 }), 'custom');
});
test('overnight preset includes the default symmetric transient configuration', () => {
    deepEqual(presetConfig('overnight').transient, { period_s: 2, duty: 'symmetric' });
});

test('OpenGL graphics results show ray tracing as inapplicable', () => {
    equal(graphicsSummary({ renderer: 'opengl', ray_tracing: false }), 'OpenGL · 光线追踪不适用');
});
