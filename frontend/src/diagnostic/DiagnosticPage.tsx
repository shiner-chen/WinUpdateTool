import { useEffect, useRef, useState } from 'react'
import { chooseDirectory, diagnosticRequest, exportDiagnostics } from './api.ts'
import { exportRequest, visibleIncidents } from './model.ts'
import { categories } from './types.ts'
import type { Category, DumpOverview, ExportResult, Overview, Scan, Source, WindowRange } from './types.ts'

const categoryKeys = Object.keys(categories) as Category[]
const sourceLabels: Record<string, string> = {
  read: '已读取', empty: '无记录', partial_history: '历史覆盖有限', denied: '权限不足',
  missing: '来源缺失', failed: '读取失败', limited: '达到采集上限',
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
  const [directory, setDirectory] = useState('')
  const [dumpIds, setDumpIds] = useState<string[]>([])
  const [browsing, setBrowsing] = useState(false)
  const [exporting, setExporting] = useState(false)
  const [exportNotice, setExportNotice] = useState('')
  const [exportResult, setExportResult] = useState<ExportResult>()

  useEffect(() => {
    diagnosticRequest<Overview>('overview').then(setOverview).catch(error => setNotice(error.message))
    diagnosticRequest<DumpOverview>('dump-type').then(setDumpOverview).catch(error => setNotice(error.message))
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
      if (chosen !== null) setDirectory(chosen)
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
      setExportResult(await exportDiagnostics<ExportResult>(exportRequest(scan.scan_id, directory.trim(), dumpIds), setExportNotice))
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
  const peak = Math.max(1, ...(scan?.buckets.map(item => total(item.counts)) ?? []))
  const estimated = scan ? scan.estimated_report_bytes + dumpIds.reduce((sum,id) => sum + (scan.dumps[id]?.size_bytes ?? 0), 0) : 0

  return <div className="diagnostic-ui">
    <div className="diag-toolbar">
      <label>时间范围 <select value={days} disabled={busy} onChange={event => setDays(Number(event.target.value))}>
        {[7,30,90].map(value => <option key={value} value={value}>最近 {value} 天</option>)}
      </select></label>
      <button className="btn btn-primary" disabled={busy} onClick={runScan}>{scanning ? '正在扫描…' : '扫描'}</button>
      <button className="btn btn-secondary" aria-expanded={exportOpen} aria-controls={exportOpen ? "diagnostic-export" : undefined} disabled={!scan || busy} onClick={() => setExportOpen(!exportOpen)}>导出诊断包</button>
    </div>
    {notice && <p role="alert" className="diag-notice">{notice}</p>}
    {exportOpen && scan && <section className="card" id="diagnostic-export">
      <h2 className="card-title">导出诊断包</h2>
      <p>{date(scan.window.start)} 至 {date(scan.window.end)} · 预计 {size(estimated)}</p>
      <form onSubmit={saveReport}>
        <div className="diag-toolbar">
          <label>保存目录 <input ref={directoryInput} value={directory} required disabled={busy} onChange={event => setDirectory(event.target.value)}/></label>
          <button className="btn btn-secondary" type="button" disabled={busy} onClick={browse}>浏览…</button>
        </div>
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
    {scan && <>
      <section className="card">
        <h2 className="card-title">故障概况</h2>
        <p>{date(scan.window.start)} 至 {date(scan.window.end)} · {incomplete ? '已采集到' : '共'} {scan.incidents.length} 次故障</p>
        <div className="diag-counts">{categoryKeys.map(key => <button key={key} type="button" aria-pressed={category === key}
          onClick={() => setCategory(category === key ? null : key)}>
          <span>{categories[key]}</span><strong>{scan.counts[key]}</strong>
        </button>)}</div>
        <Sources sources={scan.sources}/>
      </section>
      <section className="card">
        <h2 className="card-title">发生趋势</h2>
        <div className="diag-trend">{scan.buckets.map(({window,counts}) => {
          const label = new Date(window.start * 1000).toLocaleDateString('zh-CN',{month:'numeric',day:'numeric'})
          return <button key={window.start} type="button" aria-pressed={bucket?.start === window.start}
            title={date(window.start) + ' 至 ' + date(window.end)}
            aria-label={label + '，' + total(counts) + ' 次故障'}
            onClick={() => setBucket(bucket?.start === window.start ? null : window)}>
            <span>{total(counts)}</span><span className="diag-bar" style={{height: 3 + total(counts) * 66 / peak}}/><small>{label}</small>
          </button>
        })}</div>
        <details><summary>查看趋势表</summary>
          <div className="diag-scroll"><table><thead><tr><th scope="col">起始时间</th>{categoryKeys.map(key => <th key={key} scope="col">{categories[key]}</th>)}</tr></thead>
            <tbody>{scan.buckets.map(({window,counts}) => <tr key={window.start}><th scope="row">{date(window.start)}</th>{categoryKeys.map(key => <td key={key}>{counts[key]}</td>)}</tr>)}</tbody>
          </table></div>
        </details>
      </section>
      <section className="card">
        <h2 className="card-title">诊断发现</h2>
        <div className="diag-toolbar">
          <span>{events.length} 条符合当前筛选的故障</span>
          {(category || bucket) && <button className="btn btn-secondary" onClick={() => {setCategory(null);setBucket(null)}}>清除筛选</button>}
        </div>
        {!events.length && <p>{incomplete ? '已读取的来源中没有匹配故障。' : '所选范围内没有匹配故障。'}</p>}
        {scan.findings.map(finding => {
          const items = finding.incident_ids.flatMap(id => {const item = visible.get(id); return item ? [item] : []})
          if (!items.length) return null
          return <details className="diag-finding" key={finding.category + finding.signature}>
            <summary><strong>{categories[finding.category]}</strong> · {finding.signature} · {items.length} 次</summary>
            <p>首次 {date(finding.first_seen)} · 最近 {date(finding.last_seen)}</p>
            {finding.changes.length > 0 && <details><summary>故障前变更</summary><ul>{finding.changes.map((entry,index) =>
              <li key={index}>{entry.basis === 'component' ? '组件匹配' : '时间接近'} · {entry.change.title}
                {' · '}{date(entry.change.time)} · 相隔 {Math.round(entry.seconds_before / 60)} 分钟
                {entry.change.kb && ' · ' + entry.change.kb}{entry.change.inf && ' · ' + entry.change.inf}{entry.change.version && ' · ' + entry.change.version}
              </li>)}</ul></details>}
            <details><summary>原始记录</summary>{items.map(item => <div key={item.id} className="diag-incident">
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
      <h2 className="card-title">蓝屏与转储</h2>
      <p>{dumpOverview ? '当前配置 · ' + (dumpLabels[dumpOverview.current_type ?? 'unknown'] ?? '未知') : '正在读取转储配置…'}</p>
      {dumpOverview?.dumps?.length ? <ul>{dumpOverview.dumps.map((dump,index) =>
        <li key={index}>{dump.name} · {size(dump.size_bytes)} · {date(dump.modified_at)}</li>)}</ul> : null}
      {dumpOverview && <Sources sources={dumpOverview.sources}/>}
    </section>

  </div>
}
