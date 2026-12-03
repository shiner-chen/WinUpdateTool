import assert from 'node:assert/strict';
import test from 'node:test';
import { getAlerts, voltageDeviation } from './model.ts';
import type { Snapshot } from './model.ts';

test('voltage is evaluated against the identified rail with an inclusive 5% band', () => {
    assert.equal(voltageDeviation(12.6, 12), 5);
    const snapshot: Snapshot = { sampled_at: 1, disks: [], sources: [], sensors: [
        { id: 'a', name: '+12 V', kind: 'voltage', value: 12.6, nominal: 12, source: 'test' },
        { id: 'b', name: '+5 V', kind: 'voltage', value: 4.7, nominal: 5, source: 'test' },
        { id: 'c', name: '未知电源轨', kind: 'voltage', value: 9, source: 'test' },
    ] };
    const alerts = getAlerts(snapshot);
    assert.equal(alerts.length, 1);
    assert.match(alerts[0], /\+5 V/);
});

test('health alerts use real counters while unavailable values are skipped', () => {
    const snapshot: Snapshot = { sampled_at: 1, sensors: [], sources: [], disks: [
        { id: '0', model: 'SATA A', bus_type: 'SATA', media_type: 'SSD', health: 'healthy', storage_status: 'unavailable', metrics: {} },
        { id: '1', model: 'NVMe B', bus_type: 'NVMe', media_type: 'SSD', health: 'healthy', storage_status: 'read', metrics: {
            life_remaining_pct: { value: 9, source: 'test' },
            media_errors: { value: '18446744073709551616', source: 'test' },
            pending_sectors: { value: '0', source: 'test' },
        } },
    ] };
    assert.equal(getAlerts(snapshot).length, 2);
    assert(getAlerts(snapshot).every(alert => alert.includes('NVMe B')));
});
