import test from 'node:test'
import assert from 'node:assert/strict'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import Module, { createRequire } from 'node:module'
import { fileURLToPath } from 'node:url'

const require = createRequire(import.meta.url)
const __dirname = path.dirname(fileURLToPath(import.meta.url))
const { createLoopCtrlSidecar } = require('./loopctrl-sidecar.cjs')

const CYH_ELECTRON_DIR = '/Volumes/SanDisk/Projects/CY-Horizon/apps/desktop/electron'

function loadCYHBridges(tmpDir) {
  const bridgePath = path.join(CYH_ELECTRON_DIR, 'cmh-bridge.cjs')
  const approvalsPath = path.join(CYH_ELECTRON_DIR, 'approvals.cjs')
  if (!fs.existsSync(bridgePath) || !fs.existsSync(approvalsPath)) {
    return null
  }

  const { createCmhBridge } = require(bridgePath)

  // approvals.cjs imports dataroot.cjs -> electron only for app.getPath('userData').
  // Stub electron transiently in Node so real unmodified approvals.cjs executes natively.
  const origLoad = Module._load
  Module._load = function patchedLoad(request, parent, isMain) {
    if (request === 'electron') {
      return { app: { getPath: () => tmpDir } }
    }
    return origLoad.apply(this, arguments)
  }
  let setupApprovals
  try {
    ;({ setupApprovals } = require(approvalsPath))
  } finally {
    Module._load = origLoad
  }
  return { createCmhBridge, setupApprovals }
}

function parseApprovalID(mcpText) {
  const m = /approval_id:\s*([^\s·\n]+)/.exec(mcpText)
  return m ? m[1] : ''
}

test('CY-Horizon Sidecar full lifecycle with real cmh-bridge and approvals', async (t) => {
  const desktopRoot = path.resolve(__dirname, '..', '..')
  const binPath = path.join(desktopRoot, 'bin', process.platform === 'win32' ? 'loopctrl-desktop.exe' : 'loopctrl-desktop')
  assert.ok(fs.existsSync(binPath), `expected compiled binary at ${binPath}`)

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'loopctrl-cyh-'))
  t.after(() => fs.rmSync(tmpDir, { recursive: true, force: true }))

  const cyh = loadCYHBridges(tmpDir)
  assert.ok(cyh, 'CY-Horizon electron bridge files expected on disk for contract test')

  // 1. Start real CY-Horizon cmh-bridge and capture incoming events.
  const bridgeEvents = []
  const modelsStub = {
    bridgeCatalog: () => [],
    bridgeResolve: () => { throw new Error('unused') },
    streamTurn: async () => ({ text: '', calls: [], usage: {} }),
  }
  const bridge = cyh.createCmhBridge({
    models: modelsStub,
    tokens: { crew: 'cyh-crew-event-token' },
    onEvent: async (ev) => {
      bridgeEvents.push(ev)
      return { ok: true }
    },
  })
  const { port: bridgePort } = await bridge.start()
  t.after(() => bridge.stop?.())

  // 2. Initialize real CY-Horizon approvals gate.
  const ipcHandlers = new Map()
  const approvals = cyh.setupApprovals(
    { handle: (ch, fn) => ipcHandlers.set(ch, fn), removeHandler: (ch) => ipcHandlers.delete(ch) },
    () => null,
  )
  t.after(() => approvals.dispose?.())

  // 3. Start LoopCtrl Sidecar in --fake mode connected to real cmh-bridge + real approvals.
  const dataDir = path.join(tmpDir, 'loopctrl-data')
  const sidecar = createLoopCtrlSidecar({
    binary: binPath,
    fake: true,
    policy: 'payments',
    dataDir,
    record: true,
    cmhBridgeUrl: `http://127.0.0.1:${bridgePort}`,
    cmhBridgeEventToken: 'cyh-crew-event-token',
    approvals,
  })
  t.after(() => sidecar.stop())

  const ready = await sidecar.start()
  assert.equal(ready.ready, true)
  assert.equal(ready.approval_mode, 'external')
  assert.equal(ready.history_enabled, true)

  // Check mirror URLs & WebMirror Funnel refusal.
  const { controlUrl } = sidecar.getMirrorUrls()
  assert.ok(controlUrl, 'expected mirror_control_url')
  const mirrorPage = await fetch(controlUrl)
  assert.equal(mirrorPage.status, 200)
  const funnelRes = await fetch(controlUrl, { headers: { 'tailscale-funnel-request': '1' } })
  assert.equal(funnelRes.status, 403)

  // 4. Run MCP flow: connect -> launch TradeShop -> tap Pay -> approval_pending.
  const connRes = await sidecar.callMcp('phone_connect', { task: 'CYH foreign trade test' })
  assert.match(connRes.content[0].text, /settled/)

  const launchRes = await sidecar.callMcp('phone_launch', { app: 'TradeShop' })
  assert.match(launchRes.content[0].text, /settled/)

  const payRes = await sidecar.callMcp('phone_tap', { x: 200, y: 760, intent: 'Pay $12.80' })
  const payText = payRes.content[0].text
  assert.match(payText, /approval_pending/)
  const approvalId = parseApprovalID(payText)
  assert.ok(approvalId, `expected approval_id in ${payText}`)

  // Wait for webhook -> real cmh-bridge event + real CYH approvals.open().
  const deadline = Date.now() + 3000
  while (Date.now() < deadline) {
    if (bridgeEvents.some((e) => e.kind === 'approval.requested') && approvals.book.get(approvalId)) {
      break
    }
    await new Promise((r) => setTimeout(r, 25))
  }
  const bridgeEv = bridgeEvents.find((e) => e.kind === 'approval.requested')
  assert.ok(bridgeEv, 'expected approval.requested forwarded into real cmh-bridge POST /events')
  assert.equal(bridgeEv.source, 'crew')
  assert.ok(approvals.book.get(approvalId), 'expected approval opened in real CY-Horizon approvals module')

  // 5. Decide in CY-Horizon -> writeback triggers automatically -> retry MCP call settles!
  const dec = approvals.decide({ id: approvalId, decision: 'approved' })
  assert.equal(dec.ok, true)

  // Wait briefly for async POST /api/v1/needs/{id}/decide writeback.
  const decideDeadline = Date.now() + 2000
  while (Date.now() < decideDeadline) {
    const { needs } = await sidecar.needs()
    if (!needs || needs.length === 0) break
    await new Promise((r) => setTimeout(r, 20))
  }

  const paid = await sidecar.callMcp('phone_tap', {
    x: 200,
    y: 760,
    intent: 'Pay $12.80',
    approval_id: approvalId,
  })
  assert.match(paid.content[0].text, /settled/)

  // 6. Takeover, Handback, Release, and History persistence check.
  await sidecar.takeOver('fake-iphone-17')
  const { devices } = await sidecar.devices()
  assert.equal(devices[0].status, 'in_control')
  await sidecar.handBack('fake-iphone-17', 'resumed from CYH')

  await sidecar.callMcp('phone_release', { outcome: 'done', summary: 'Order paid' })
  const hist = await sidecar.history()
  assert.ok(Array.isArray(hist.tasks) && hist.tasks.length >= 1, 'expected task persisted in history API')
})
