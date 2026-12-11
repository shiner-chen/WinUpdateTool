import assert from 'node:assert/strict';
import test from 'node:test';
import * as chart from './chart.ts';

const sample = [{ t: 0, v: 0 }, { t: 1000, v: null }, { t: 2000, v: 120 }];

test('missing readings split the line and zero remains a real sample', () => {
    assert.equal(typeof chart.splitSegments, 'function');
    assert.deepEqual(chart.splitSegments(sample), [[sample[0]], [sample[2]]]);
    const range = chart.rangeFor(100, sample);
    assert.equal(range.min, 0);
    assert.ok(range.max >= 120);
});

test('unsorted timestamps are ordered and a sampling gap stays disconnected', () => {
    const points = [{ t: 12000, v: 8 }, { t: 1000, v: 3 }, { t: 0, v: 2 }];
    assert.deepEqual(chart.splitSegments(points), [[points[2], points[1]], [points[0]]]);
});

test('range uses the configured axis while in range and includes negative samples', () => {
    assert.deepEqual(chart.rangeFor(115, sample.slice(0, 2)), { min: 0, max: 115 });
    const range = chart.rangeFor(100, [{ t: 0, v: -4 }]);
    assert.ok(range.min <= -4);
    assert.equal(range.max, 100);
});

test('pixel buckets retain the peaks, troughs, and endpoints in time order', () => {
    const points = [10, 5, 80, 12, 2, 1, 7].map((v, t) => ({ t, v }));
    assert.deepEqual(chart.bucketExtrema(points, { start_ms: 0, end_ms: 7 }, 2),
        [points[0], points[1], points[2], points[3], points[4], points[5], points[6]]);
    assert.deepEqual(chart.bucketExtrema(points, { start_ms: 0, end_ms: 7 }, 0),
        [points[0], points[2], points[5], points[6]]);
});

test('an inspection cursor does not carry a former value across a gap', () => {
    const points = [{ t: 0, v: 8 }, { t: 1000, v: 10 }, { t: 8000, v: 13 }];
    assert.equal(chart.nearestPoint(points, 1100), points[1]);
    assert.equal(chart.nearestPoint(points, 4000), undefined);
});
