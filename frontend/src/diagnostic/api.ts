type Envelope<T> = {success: boolean; data?: T; message?: string}
type ExportEvent<T> = {type: 'log'; message: string} | {type: 'result'; result: Envelope<T>}

function extract<T>(result: Envelope<T>): T {
  if (!result.success || result.data === undefined) throw Error(result.message || '请求未完成')
  return result.data
}

export async function diagnosticRequest<T>(endpoint: string, body?: object): Promise<T> {
  const response = await fetch('/api/v1/diagnostic/' + endpoint, body ? {
    method: 'POST', headers: {'Content-Type':'application/json'}, body: JSON.stringify(body),
  } : {cache: 'no-store'})
  if (!response.headers.get('content-type')?.includes('json')) throw Error('请求失败（HTTP ' + response.status + '）')
  return extract(await response.json() as Envelope<T>)
}

export async function exportDiagnostics<T>(body: object, onLog: (message: string) => void): Promise<T> {
  const response = await fetch('/api/v1/diagnostic/export', {
    method: 'POST', headers: {'Content-Type':'application/json', Accept:'application/x-ndjson'}, body: JSON.stringify(body),
  })
  if (!response.headers.get('content-type')?.includes('application/x-ndjson')) {
    if (!response.headers.get('content-type')?.includes('json')) throw Error('导出失败（HTTP ' + response.status + '）')
    return extract(await response.json() as Envelope<T>)
  }
  if (!response.body) throw Error('无法读取导出进度')
  const reader = response.body.pipeThrough(new TextDecoderStream()).getReader()
  let pending = ''
  const handle = (line: string) => {
    const event = JSON.parse(line) as ExportEvent<T>
    if (event.type === 'log') onLog(event.message)
    else return event.result
  }
  try {
    while (true) {
      const chunk = await reader.read()
      if (chunk.done) break
      pending += chunk.value
      const lines = pending.split('\n')
      pending = lines.pop() ?? ''
      for (const line of lines) {
        if (!line.trim()) continue
        const result = handle(line)
        if (result) return extract(result)
      }
    }
    if (pending.trim()) {
      const result = handle(pending)
      if (result) return extract(result)
    }
    throw Error('导出连接中断，请检查目标目录')
  } finally {
    reader.releaseLock()
  }
}

declare global {
  interface Window {
    choosePatchDirectory?: (currentDirectory: string) => Promise<string | null>;
  }
}

export function chooseDirectory(path: string) {
  if (!window.choosePatchDirectory) throw Error('目录选择不可用，请手动输入目录')
  return window.choosePatchDirectory(path)
}
