#!/usr/bin/env node
// Whole-scene reference: render a scene JSON (schema v1, its `root`) through the shaders library.
// Usage: node render-scene.mjs --scene scene.json --width 1920 --height 1080 --time 0 --frames 6 [--tone aces] --out out.png
//   --frames N  extra settle frames. The web runs compute (frost blur) before render passes, so stacked
//               frosted glass needs 2+ frames, or it renders black or dark. Use 6.
//   --tone      needs the presetRenderer toneMapping patch in the LumenEngine CLAUDE.md command.
//   File paths in the scene (photos, .bin shapes) are served from a local route and rewritten to URLs.
//   Compare with: lumenexport still --scene scene.json --color displayP3 --format png8 (numbers equal the web canvas).

import http from 'node:http'
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import puppeteer from 'puppeteer-core'

const here = path.dirname(fileURLToPath(import.meta.url))
const args = Object.fromEntries(
  process.argv.slice(2).reduce((acc, a, i, arr) => (a.startsWith('--') ? [...acc, [a.slice(2), arr[i + 1]]] : acc), [])
)
const shader = args.shader
const time = Number(args.time ?? 0)
const size = Number(args.size ?? 256)
const W = Number(args.width ?? size), H = Number(args.height ?? size)
const rootProps = args.props ? JSON.parse(args.props) : {}
// --scene <file>: a schema v1 document (its `root`) or a library preset ({components}).
let sceneRoot = null
if (args.scene) {
  const doc = JSON.parse(fs.readFileSync(args.scene, 'utf8'))
  let n = 0
  const strip = (node) => ({ type: node.type, id: node.id ?? `n${n++}`, props: node.props ?? {}, ...(node.children ? { children: node.children.map(strip) } : {}) })
  sceneRoot = doc.root ? strip(doc.root) : doc.components[0]
  globalThis.__rewrite = (n) => { if (typeof n === 'string') return (n.startsWith('/') && fs.existsSync(n)) ? `http://127.0.0.1:${globalThis.__port}/f?p=${encodeURIComponent(n)}` : n; if (Array.isArray(n)) return n.map(globalThis.__rewrite); if (n && typeof n === 'object') return Object.fromEntries(Object.entries(n).map(([k,v]) => [k, globalThis.__rewrite(v)])); return n }
}
const out = args.out
if (!out) { console.error('missing --out'); process.exit(2) }
if (!shader && !sceneRoot) { console.error('missing --shader or --scene'); process.exit(2) }

const html = `<!doctype html><html><body style="margin:0;background:transparent;overflow:hidden">
<div style="width:${W}px;height:${H}px;overflow:hidden"><canvas id="c" width="${W}" height="${H}" style="display:block;width:${W}px;height:${H}px"></canvas></div>
<script type="module" src="/bundle.js"></script></body></html>`

const server = http.createServer((req, res) => {
  if (req.url.startsWith('/f?p=')) { const p = decodeURIComponent(req.url.slice(5)); try { const b = fs.readFileSync(p); res.setHeader('content-type', p.endsWith('.jpg')||p.endsWith('.jpeg')?'image/jpeg':p.endsWith('.png')?'image/png':'application/octet-stream'); res.setHeader('access-control-allow-origin','*'); res.end(b) } catch { res.statusCode = 404; res.end() } return }
  if (req.url === '/bundle.js') { res.setHeader('content-type', 'text/javascript; charset=utf-8'); res.end(fs.readFileSync(path.join(here, 'bundle.js'))); return }
  res.setHeader('content-type', 'text/html; charset=utf-8'); res.end(html)
})
await new Promise(r => server.listen(0, '127.0.0.1', r))
const port = server.address().port
globalThis.__port = port
if (sceneRoot) sceneRoot = globalThis.__rewrite(sceneRoot)

const browser = await puppeteer.launch({
  executablePath: '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
  headless: true,
  args: ['--enable-unsafe-webgpu', '--enable-features=WebGPU', '--use-angle=metal', '--force-device-scale-factor=1', '--no-first-run'],
  defaultViewport: { width: W + 64, height: H + 64, deviceScaleFactor: 1 },
})
let exitCode = 0
try {
  const page = await browser.newPage()
  page.on('console', m => console.error('[page]', m.type(), m.text()))
  page.on('pageerror', e => console.error('[pageerror]', e.message))
  await page.goto(`http://127.0.0.1:${port}/`); await page.waitForFunction(() => window.__shaders, { timeout: 30000 })
  const result = await page.evaluate(async (shader, time, rootProps, sceneRoot, toneMode, extraFrames) => {
    const info = {}
    const adapter = navigator.gpu ? await navigator.gpu.requestAdapter() : null
    info.adapter = adapter ? (adapter.info ? { vendor: adapter.info.vendor, architecture: adapter.info.architecture, description: adapter.info.description } : 'yes') : null
    if (!adapter) return info
    const { createRendererFromJSON, getAllShaders } = window.__shaders
    const def = sceneRoot ? {requiresChild: false} : getAllShaders().find(s => s.definition.name === shader)?.definition
    if (!def) { info.error = `unknown shader ${shader}`; return info }
    info.requiresChild = !!def.requiresChild
    const comp = sceneRoot ?? { type: shader, id: 'root-shader', props: rootProps } // props {} => every prop uses its definition default
    if (def.requiresChild) {
      comp.children = [{ type: 'Group', id: 'child-group', props: {}, children: [
        { type: 'SolidColor', id: 'bg', props: { color: '#1a3a6c' } },
        { type: 'Line', id: 'line', props: {} },
      ] }]
    }
    const canvas = document.getElementById('c')
    const r = createRendererFromJSON({ components: [comp] }, toneMode ? { toneMapping: toneMode } : undefined)
    await r.initialize(canvas)
    // Frame-locked clock: first locked call restarts clocks at 0 then adds deltaSeconds.
    // Warm-up with delta 0 (pipelines / async assets), then one jump to `time`, then repaint with 0.
    await r.renderFrame({ deltaSeconds: 0 })
    await new Promise(res => setTimeout(res, 4000))
    await r.renderFrame({ deltaSeconds: time })
    await new Promise(res => setTimeout(res, 100))
    for (let k = 0; k < (extraFrames|0); k++) { await r.renderFrame({ deltaSeconds: 0 }); await new Promise(res => setTimeout(res, 50)) }
    await r.renderFrame({ deltaSeconds: 0, waitForGpu: false })
    // Read back in the same task as the draw, before the canvas texture is presented/expired.
    info.png = canvas.toDataURL('image/png'); info.canvasSize = [canvas.width, canvas.height]
    // Also sample one pixel via 2D canvas for alpha check
    return info
  }, shader, time, rootProps, sceneRoot, args.tone ?? null, Number(args.frames ?? 0))
  console.error('adapter:', JSON.stringify(result.adapter), 'requiresChild:', result.requiresChild, 'canvas:', result.canvasSize)
  if (result.error) throw new Error(result.error)
  if (!result.png) throw new Error('no WebGPU adapter')
  fs.mkdirSync(path.dirname(out), { recursive: true })
  fs.writeFileSync(out, Buffer.from(result.png.split(',')[1], 'base64'))
  console.log(out)
} catch (e) {
  console.error('FAILED:', e.message); exitCode = 1
} finally {
  await browser.close(); server.close()
}
process.exit(exitCode)
