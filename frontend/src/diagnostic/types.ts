export const categories = {
  blue_screen: '蓝屏',
  unexpected_shutdown: '异常关机',
  app_crash: '应用崩溃',
  graphics_reset: '显示驱动重置',
  hardware_driver: '硬件与驱动异常',
} as const

export type EventLog = 'System' | 'Application'
export type Category = keyof typeof categories
export type WindowRange = { start: number; end: number }
export type Counts = Record<Category, number>
export type Source = { source: string; status: string; detail?: string; retained_window?: WindowRange }
export type Machine = {
  model?: string; manufacturer?: string; board?: string; bios?: string; windows?: string;
  architecture?: string; build?: string; cpu?: string; memory_bytes?: number; last_boot?: number;
  disk?: {name: string; free_bytes: number; total_bytes: number};
}
export type Dump = { kind: string; name: string; size_bytes: number; modified_at: number }
type Evidence = {
  channel: string; provider: string; event_id: number; record_id: number; recorded_at: number;
  fields: Record<string, string>; message?: string;
}
export type Incident = {
  id: number; category: Category; time: number; time_basis: string; signature: string; evidence: Evidence[];
}
type RelatedChange = {
  basis: string; seconds_before: number;
  change: { kind: string; time: number; title: string; kb?: string; inf?: string; version?: string };
}
export type Finding = {
  category: Category; signature: string; first_seen: number; last_seen: number;
  count: number; incident_ids: number[]; changes: RelatedChange[];
}
export type Scan = {
  scan_id: string; days: number; window: WindowRange; sources: Source[]; counts: Counts;
  buckets: {window: WindowRange; counts: Counts}[]; incidents: Incident[]; findings: Finding[];
  dumps: Record<string, Dump>; estimated_report_bytes: number;
}
export type Overview = { machine?: Machine; sources: Source[] }
export type DumpOverview = { current_type?: string; dumps?: Dump[]; sources: Source[] }
export type ExportResult = {
  path: string; size_bytes: number; items: { name: string; status: string; detail?: string }[];
}
