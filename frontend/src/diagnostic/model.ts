import type { Category, EventLog, WindowRange } from './types.ts'

export function visibleIncidents<T extends { category: Category; time: number }>(
  incidents: readonly T[], category: Category | null, bucket: WindowRange | null,
) {
  return incidents.filter(item =>
    (!category || item.category === category) &&
    (!bucket || (item.time >= bucket.start && item.time < bucket.end)),
  )
}

export function exportRequest(scanId: string, directory: string, dumps: readonly string[], logs: readonly EventLog[] = []) {
  return {
    scan_id: scanId, output_path: directory, dump_ids: [...dumps],
    ...(logs.length ? { event_logs: [...logs] } : {}),
  }
}
