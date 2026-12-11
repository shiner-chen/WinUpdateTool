import { useEffect, useRef, useState } from 'react'
import { chooseDirectory, diagnosticRequest, exportDiagnostics } from './api.ts'
import { exportRequest, visibleIncidents } from './model.ts'
import { savedDirectory, saveDirectory } from '../settings.ts'
import { categories } from './types.ts'
import type { Category, DumpOverview, EventLog, ExportResult, Overview, Scan, Source, WindowRange } from './types.ts'

const categoryKeys = Object.keys(categories) as Category[]
const categoryIcons: Record<Category, string> = {
  blue_screen: '⊞', unexpected_shutdown: '⏻', app_crash: '!', graphics_reset: '◈', hardware_driver: '▦',
}
const sourceLabels: Record<string, string> = {
  read: '已读取', empty: '无记录', partial_history: '历史覆盖有限', denied: '权限不足',
  missing: '来源缺失', failed: '读取失败', limited: '达到采集上限', partial: '部分记录不可读',
}
const eventLogLabels: Record<EventLog, string> = {
  System: '系统事件日志（System）', Application: '应用程序事件日志（Application）',
}
const dumpLabels: Record<string, string> = {
  none: '关闭', small: '小内存转储', complete: '完整内存转储', kernel: '内核转储',
  automatic: '自动内存转储', active: '活动内存转储', unknown: '未知',
}

function date(seconds: number) {
  return new Date(seconds * 1000).toLocaleString('zh-CN')
}

function size(bytes?: number) {
  if (bytes == null) return '不可用'
  return bytes >= 1073741824 ? (bytes / 1073741824).toFixed(1) + ' GiB' : (bytes / 1048576).toFixed(1) + ' MiB'
}

function Sources({sources}: {sources: Source[]}) {
  if (!sources.length) return null
  return <details className="diag-sources">
    <summary>采集状态</summary>
    <ul>{sources.map((source, index) => <li key={index}>
      {source.source} · {sourceLabels[source.status] ?? source.status}
      {source.retained_window && <> · {date(source.retained_window.start)} 至 {date(source.retained_window.end)}</>}
      {source.detail && <div>{source.detail}</div>}
    </li>)}</ul>
  </details>
}

export function DiagnosticPage() {
  const [overview, setOverview] = useState<Overview>()
  const [dumpOverview, setDumpOverview] = useState<DumpOverview>()
  const [notice, setNotice] = useState('')
  const [days, setDays] = useState(7)
  const [scan, setScan] = useState<Scan>()
  const [scanning, setScanning] = useState(false)
  const [category, setCategory] = useState<Category | null>(null)
  const [bucket, setBucket] = useState<WindowRange | null>(null)
  const [exportOpen, setExportOpen] = useState(false)
  const directoryInput = useRef<HTMLInputElement>(null)
  const [directory, setDirectory] = useState(() => savedDirectory('diagnostics'))
  const [dumpIds, setDumpIds] = useState<string[]>([])
  const [eventLogs, setEventLogs] = useState<EventLog[]>([])
  const [browsing, setBrowsing] = useState(false)
  const [exporting, setExporting] = useState(false)
  const [exportNotice, setExportNotice] = useState('')
  const [exportResult, setExportResult] = useState<ExportResult>()

  useEffect(() => {
    diagnosticRequest<Overview>('overview').then(setOverview).catch(error => setNotice(error.message))
    diagnosticRequest<DumpOverview>('dump-type').then(setDumpOverview).catch(error => setNotice(error.message))
  }, [])

  useEffect(() => {
    const update = () => setDirectory(savedDirectory('diagnostics'))
    window.addEventListener('diagnostic-directory-changed', update)
    update()
    return () => window.removeEventListener('diagnostic-directory-changed', update)
  }, [])

  useEffect(() => {
    if (exportOpen) directoryInput.current?.focus()
  }, [exportOpen])

  async function runScan() {
    setScanning(true)
    setNotice('')
    try {
      const result = await diagnosticRequest<Scan>('scan', {days})
      setScan(result)
      setCategory(null)
      setBucket(null)
      setDumpIds([])
      setEventLogs([])
      setExportOpen(false)
      setExportNotice('')
      setExportResult(undefined)
    } catch (error) {
      setNotice(error instanceof Error ? error.message : String(error))
    } finally {
      setScanning(false)
    }
  }

  async function browse() {
    setBrowsing(true)
    setExportNotice('')
    try {
      const chosen = await chooseDirectory(directory)
      if (chosen === null) return
      setExportNotice('正在保存目录…')
      await saveDirectory('diagnostics', chosen)
      setExportNotice('诊断包导出目录已更新。')
    } catch (error) {
      setExportNotice(error instanceof Error ? error.message : String(error))
    } finally {
      setBrowsing(false)
    }
  }

  async function saveReport(event: React.FormEvent) {
    event.preventDefault()
    if (!scan) return
    setExporting(true)
    setExportResult(undefined)
    setExportNotice('正在准备诊断包…')
    try {
      setExportResult(await exportDiagnostics<ExportResult>(exportRequest(scan.scan_id, directory.trim(), dumpIds, eventLogs), setExportNotice))
      setExportNotice('诊断包已导出')
    } catch (error) {
      setExportNotice(error instanceof Error ? error.message : String(error))
    } finally {
      setExporting(false)
    }
  }

  const machine = overview?.machine
  const busy = scanning || exporting || browsing
  const incomplete = scan?.sources.some(source => !['read','empty'].includes(source.status))
  const events = scan ? visibleIncidents(scan.incidents, category, bucket) : []
  const visible = new Map(events.map(item => [item.id, item]))
  const total = (counts: Record<Category,number>) => categoryKeys.reduce((sum, key) => sum + counts[key], 0)
  const maxCount = Math.max(0, ...(scan?.buckets.map(item => total(item.counts)) ?? []))
  const unit = Math.max(1, Math.ceil(maxCount / 4))
  const axisMax = unit * 4
  const estimated = scan ? scan.estimated_report_bytes + dumpIds.reduce((sum,id) => sum + (scan.dumps[id]?.size_bytes ?? 0), 0) : 0

  return <div className="diagnostic-ui">
    <header className="diag-header">
      <div className="diag-heading">
        <span className="diag-heading-icon" aria-hidden="true">⌁</span>
        <div><h1>故障诊断</h1><p>查看蓝屏、异常关机和应用崩溃等 Windows 事件。</p></div>
      </div>
      <div className="diag-toolbar diag-actions">
        <label><span className="diag-sr-only">时间范围</span> <select value={days} disabled={busy} onChange={event => setDays(Number(event.target.value))}>
        {[7,30,90].map(value => <option key={value} value={value}>最近 {value} 天</option>)}
      </select></label>
      <button className="btn btn-primary" disabled={busy} onClick={runScan}>{scanning ? '正在扫描…' : '扫描'}</button>
      <button className="btn btn-secondary" aria-expanded={exportOpen} aria-controls={exportOpen ? "diagnostic-export" : undefined} disabled={!scan || busy} onClick={() => setExportOpen(!exportOpen)}>导出诊断包</button>
      </div>
    </header>
    {notice && <p role="alert" className="diag-notice">{notice}</p>}
    {exportOpen && scan && <section className="card" id="diagnostic-export">
      <h2 className="card-title">导出诊断包</h2>
      <p>{date(scan.window.start)} 至 {date(scan.window.end)} · 预计 {size(estimated)}{eventLogs.length > 0 && '（另加所选事件日志）'}</p>
      <form onSubmit={saveReport}>
        <div className="diag-toolbar">
          <label>保存目录 <input ref={directoryInput} value={directory} required disabled={busy} onChange={event => setDirectory(event.target.value)}/></label>
          <button className="btn btn-secondary" type="button" disabled={busy} onClick={browse}>浏览…</button>
        </div>
        <fieldset>
          <legend>附带 Windows 事件日志</legend>
          <p>导出扫描时间范围内所选通道的事件，可用事件查看器打开。</p>
          {(Object.keys(eventLogLabels) as EventLog[]).map(channel => <label key={channel} className="diag-check">
            <input type="checkbox" disabled={busy} checked={eventLogs.includes(channel)} onChange={event =>
              setEventLogs(event.target.checked ? [...eventLogs, channel] : eventLogs.filter(value => value !== channel))}/>
            {eventLogLabels[channel]}
          </label>)}
        </fieldset>
        {Object.entries(scan.dumps).length > 0 && <fieldset>
          <legend>附带转储文件</legend>
          <p>转储可能包含进程或系统内存数据。</p>
          {Object.entries(scan.dumps).map(([id,dump]) => <label key={id} className="diag-check">
            <input type="checkbox" disabled={busy} checked={dumpIds.includes(id)} onChange={event =>
              setDumpIds(event.target.checked ? [...dumpIds,id] : dumpIds.filter(value => value !== id))}/>
            {dump.name} · {size(dump.size_bytes)}
          </label>)}
        </fieldset>}
        <button className="btn btn-primary" type="submit" disabled={busy || !directory.trim()}>保存 ZIP</button>
      </form>
      {exportNotice && <p role="status">{exportNotice}</p>}
      {exportResult && <><p className="diag-path">{exportResult.path} · {size(exportResult.size_bytes)}</p>
        <ul>{exportResult.items.map((item,index) => <li key={index}>{item.name} · {item.status === 'included' ? '已导出' : '已跳过'}{item.detail && ' · ' + item.detail}</li>)}</ul></>}
    </section>}
    <section className="diag-counts" aria-label="故障分类">
      {categoryKeys.map(key => <button key={key} type="button" className="diag-metric" data-category={key}
        aria-pressed={category === key} disabled={!scan} onClick={() => setCategory(category === key ? null : key)}>
        <span className="diag-metric-value"><span className="diag-category-icon" aria-hidden="true">{categoryIcons[key]}</span>
          <strong>{scan?.counts[key] ?? '—'}</strong>
        </span>
        <span className="diag-metric-label">{categories[key]}</span>
      </button>)}
    </section>
    {!scan && <section className="card diag-empty" role="status">
      <h2 className="card-title">{scanning ? '正在读取 Windows 事件…' : '等待扫描'}</h2>
      <p>{scanning ? '扫描完成后会显示故障趋势和原始记录。' : '选择时间范围并点击「扫描」查看故障记录。'}</p>
    </section>}
    {scan && <>
      <section className="card diag-chart">
        <h2 className="card-title">发生趋势</h2>
        <p className="diag-muted">{date(scan.window.start)} 至 {date(scan.window.end)} · {incomplete ? '已采集到' : '共'} {scan.incidents.length} 次故障 · {scan.days === 7 ? '按日' : '按周'}</p>
        <div className="diag-plot">
          <div className="diag-axis" aria-hidden="true">{[4,3,2,1,0].map(step => <span key={step}>{step * unit}</span>)}</div>
          <div className="diag-trend">{scan.buckets.map(({window,counts}) => {
            const label = new Date(window.start * 1000).toLocaleDateString('zh-CN',{month:'numeric',day:'numeric'})
            return <button key={window.start} type="button" aria-pressed={bucket?.start === window.start}
              title={date(window.start) + ' 至 ' + date(window.end)}
              aria-label={label + '，' + total(counts) + ' 次故障'}
              onClick={() => setBucket(bucket?.start === window.start ? null : window)}>
              <span className="diag-grid-column">
                <span className="diag-stack">
                  {categoryKeys.filter(key => counts[key] > 0).map(key => <span key={key}
                    data-category={key} style={{height: (counts[key] / axisMax) * 100 + '%'}}/>)}
                </span>
              </span>
              <small>{label}</small>
            </button>
          })}</div>
        </div>
        <ul className="diag-legend" aria-label="图例">{categoryKeys.map(key => <li key={key} data-category={key}>
          <span aria-hidden="true"/>{categories[key]}
        </li>)}</ul>
        <Sources sources={scan.sources}/>
        <details><summary>查看趋势表</summary>
          <div className="diag-scroll"><table><thead><tr><th scope="col">起始时间</th>{categoryKeys.map(key => <th key={key} scope="col">{categories[key]}</th>)}</tr></thead>
            <tbody>{scan.buckets.map(({window,counts}) => <tr key={window.start}><th scope="row">{date(window.start)}</th>{categoryKeys.map(key => <td key={key}>{counts[key]}</td>)}</tr>)}</tbody>
          </table></div>
        </details>
      </section>
      <section className="diag-findings">
        <h2 className="card-title">诊断发现</h2>
        <div className="diag-toolbar">
          <span>{events.length} 条符合当前筛选的故障</span>
          {(category || bucket) && <button className="btn btn-secondary" onClick={() => {setCategory(null);setBucket(null)}}>清除筛选</button>}
        </div>
        {!events.length && <p className="card diag-muted">{incomplete ? '已读取的来源中没有匹配故障。' : '所选范围内没有匹配故障。'}</p>}
        {scan.findings.map(finding => {
          const items = finding.incident_ids.flatMap(id => {const item = visible.get(id); return item ? [item] : []})
          if (!items.length) return null
          return <details className="card diag-finding" data-category={finding.category} key={finding.category + finding.signature}>
            <summary className="diag-finding-title">
              <span className="diag-category-icon" aria-hidden="true">{categoryIcons[finding.category]}</span>
              <span><strong>{categories[finding.category]} · {finding.signature}</strong>
                <small>{items.length} 次 · 首次 {date(finding.first_seen)} · 最近 {date(finding.last_seen)}</small>
              </span>
            </summary>
            {finding.changes.length > 0 && <details className="diag-evidence"><summary>故障前变更</summary><ul>{finding.changes.map((entry,index) =>
              <li key={index}>{entry.basis === 'component' ? '组件匹配' : '时间接近'} · {entry.change.title}
                {' · '}{date(entry.change.time)} · 相隔 {Math.round(entry.seconds_before / 60)} 分钟
                {entry.change.kb && ' · ' + entry.change.kb}{entry.change.inf && ' · ' + entry.change.inf}{entry.change.version && ' · ' + entry.change.version}
              </li>)}</ul></details>}
            <details className="diag-evidence"><summary>原始记录</summary>{items.map(item => <div key={item.id} className="diag-incident">
              <strong>{item.time_basis === 'occurred' ? '发生时间' : '记录时间'} {date(item.time)}</strong>
              {item.evidence.map(entry => <details key={entry.channel + entry.record_id}>
                <summary>{entry.provider} · 事件 {entry.event_id} · {date(entry.recorded_at)}</summary>
                <p>{entry.channel} · 记录 {entry.record_id}{entry.recorded_at < scan.window.start || entry.recorded_at >= scan.window.end ? ' · 窗口外的归并证据' : ''}</p>
                {entry.message && <pre>{entry.message}</pre>}
                {Object.keys(entry.fields).length > 0 && <pre>{Object.entries(entry.fields).map(([key,value]) => key + ' = ' + value).join('\n')}</pre>}
              </details>)}
            </div>)}</details>
          </details>
        })}
      </section>
    </>}
    <section className="card">
      <h2 className="card-title">系统概况</h2>
      <dl className="diag-machine">
        {[
          ['型号', machine?.model], ['主板', machine?.board], ['BIOS', machine?.bios],
          ['Windows', [machine?.windows, machine?.build, machine?.architecture].filter(Boolean).join(' · ')],
          ['处理器', machine?.cpu], ['内存', size(machine?.memory_bytes)],
          ['上次启动', machine?.last_boot ? date(machine.last_boot) : undefined],
          ['系统盘可用', machine?.disk ? size(machine.disk.free_bytes) + ' / ' + size(machine.disk.total_bytes) : undefined],
        ].map(([label, value]) => <div key={label}><dt>{label}</dt><dd>{value || (overview ? '不可用' : '读取中…')}</dd></div>)}
      </dl>
      {overview && <Sources sources={overview.sources}/>}
    </section>
    <section className="card">
      <h2 className="card-title">蓝屏与转储</h2>
      <p>{dumpOverview ? '当前配置 · ' + (dumpLabels[dumpOverview.current_type ?? 'unknown'] ?? '未知') : '正在读取转储配置…'}</p>
      {dumpOverview?.dumps?.length ? <ul>{dumpOverview.dumps.map((dump,index) =>
        <li key={index}>{dump.name} · {size(dump.size_bytes)} · {date(dump.modified_at)}</li>)}</ul> : null}
      {dumpOverview && <Sources sources={dumpOverview.sources}/>}
    </section>

  </div>
}
