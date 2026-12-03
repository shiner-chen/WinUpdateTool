import { createRoot } from 'react-dom/client'
import { DiagnosticPage } from './DiagnosticPage.tsx'
import './diagnostic.css'

const host = document.getElementById('diagnostic-root')
if (host) {
  const mount = () => {
    createRoot(host).render(<DiagnosticPage />)
  }
  if (host.closest('.page')?.classList.contains('active')) mount()
  else window.addEventListener('diagnostic-open', mount, {once:true})
}
