import test from 'node:test'
import assert from 'node:assert/strict'
import { visibleIncidents, exportRequest } from './model.ts'

test('filtering honors a half-open bucket and leaves the scan and export scope intact', () => {
  const scan = {scan_id: 'scan', incidents: [
    {id: 1, time: 10, category: 'app_crash'},
    {id: 2, time: 20, category: 'app_crash'},
    {id: 3, time: 12, category: 'graphics_reset'},
  ]} as const
  assert.deepEqual(visibleIncidents(scan.incidents, 'app_crash', {start:10,end:20}).map(item => item.id), [1])
  assert.deepEqual(exportRequest(scan.scan_id, 'C:/Reports', []),
    {scan_id:'scan',output_path:'C:/Reports',dump_ids:[]})
  assert.equal(scan.incidents.length, 3)
})

test('export includes only the selected Windows event channels', () => {
  assert.deepEqual(exportRequest('scan', 'C:/Reports', ['dump'], ['System', 'Application']),
    {scan_id:'scan',output_path:'C:/Reports',dump_ids:['dump'],event_logs:['System','Application']})
})
