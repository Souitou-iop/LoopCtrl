'use strict'

// Drop-in LoopCtrl Desktop Sidecar adapter for CY-Horizon Electron main process.
// Spawns `loopctrl-desktop daemon --print-ready`, forwards Gateway events into
// CY-Horizon's cmh-bridge POST /events (`{ kind, payload }`), bridges
// approval.requested into CY-Horizon approvals.cjs (avoiding double approval
// popups), and exposes safe WebMirror URLs for WebContentsView embedding.

const crypto = require('node:crypto')
const http = require('node:http')
const path = require('node:path')
const { spawn } = require('node:child_process')

function readJsonBody(req, maxBytes = 1024 * 1024) {
  return new Promise((resolve, reject) => {
    let total = 0
    const chunks = []
    req.on('data', (chunk) => {
      total += chunk.length
      if (total > maxBytes) {
        reject(Object.assign(new Error('body too large'), { status: 413 }))
        req.destroy()
        return
      }
      chunks.push(chunk)
    })
    req.on('end', () => {
      const text = Buffer.concat(chunks).toString('utf8').trim()
      if (!text) return resolve(null)
      try {
        resolve(JSON.parse(text))
      } catch (err) {
        reject(Object.assign(new Error('invalid json: ' + err.message), { status: 400 }))
      }
    })
    req.on('error', reject)
  })
}

function constantEqual(a, b) {
  const x = Buffer.from(String(a))
  const y = Buffer.from(String(b))
  return x.length === y.length && crypto.timingSafeEqual(x, y)
}

function createLoopCtrlSidecar(opts = {}) {
  const binary = opts.binary ? path.resolve(String(opts.binary)) : 'loopctrl-desktop'
  const fetchFn = opts.fetchFn || globalThis.fetch
  const log = typeof opts.log === 'function' ? opts.log : () => {}
  const onEvent = typeof opts.onEvent === 'function' ? opts.onEvent : () => {}
  const shutdownMs = Number(opts.shutdownMs) || 5000
  const startTimeoutMs = Number(opts.startTimeoutMs) || 15000

  let child = null
  let eventServer = null
  let eventPort = 0
  const eventToken = crypto.randomBytes(24).toString('hex')
  let ready = null
  let offApprovals = null
  let closing = false
  const openNeedIds = new Set()

  async function startEventServer() {
    if (eventServer) return
    eventServer = http.createServer(async (req, res) => {
      const hostHeader = String(req.headers.host || '')
      if (req.headers.origin || hostHeader !== `127.0.0.1:${eventPort}`) {
        res.writeHead(403, { 'content-type': 'application/json' })
        return res.end(JSON.stringify({ ok: false, error: 'forbidden' }))
      }
      const auth = /^Bearer (.+)$/.exec(String(req.headers.authorization || ''))
      if (!auth || !constantEqual(auth[1], eventToken)) {
        res.writeHead(401, { 'content-type': 'application/json' })
        return res.end(JSON.stringify({ ok: false, error: 'unauthorized' }))
      }
      if (req.method !== 'POST' || req.url !== '/events') {
        res.writeHead(404, { 'content-type': 'application/json' })
        return res.end(JSON.stringify({ ok: false, error: 'not found' }))
      }
      try {
        const body = await readJsonBody(req)
        if (!body || typeof body !== 'object' || !body.payload || typeof body.payload !== 'object') {
          res.writeHead(400, { 'content-type': 'application/json' })
          return res.end(JSON.stringify({ ok: false, error: 'payload required' }))
        }
        await handleIncomingEvent(body)
        res.writeHead(202, { 'content-type': 'application/json' })
        res.end(JSON.stringify({ ok: true }))
      } catch (err) {
        res.writeHead(err.status || 500, { 'content-type': 'application/json' })
        res.end(JSON.stringify({ ok: false, error: err.message }))
      }
    })
    await new Promise((resolve, reject) => {
      eventServer.once('error', reject)
      eventServer.listen({ host: '127.0.0.1', port: 0, exclusive: true }, () => {
        eventServer.off('error', reject)
        eventPort = eventServer.address().port
        resolve()
      })
    })
  }

  async function handleIncomingEvent(env) {
    try {
      onEvent(env)
    } catch (e) {
      log(`[loopctrl-sidecar] onEvent error: ${e.message}`)
    }

    if (opts.cmhBridgeUrl && opts.cmhBridgeEventToken) {
      try {
        const url = String(opts.cmhBridgeUrl).replace(/\/+$/, '') + '/events'
        await fetchFn(url, {
          method: 'POST',
          headers: {
            'content-type': 'application/json',
            authorization: `Bearer ${opts.cmhBridgeEventToken}`,
          },
          body: JSON.stringify({ kind: env.kind, payload: env.payload }),
        })
      } catch (e) {
        log(`[loopctrl-sidecar] cmh-bridge forward failed: ${e.message}`)
      }
    }

    if (env.kind === 'approval.requested' && opts.approvals && typeof opts.approvals.open === 'function') {
      const ev = env.payload || {}
      const reqData = ev.data || {}
      const needId = reqData.id || ev.id
      if (needId) {
        openNeedIds.add(needId)
        opts.approvals.open({
          id: needId,
          kind: 'loopctrl_phone',
          channel: 'loopctrl',
          to: reqData.device_name || ev.device_id || 'iPhone',
          subject: reqData.rule || 'phone_action',
          text: reqData.summary || ev.detail || 'Approve phone action',
          timeoutMs: 60_000,
        })
      }
    }
  }

  function wireApprovalsBridge() {
    if (!opts.approvals || typeof opts.approvals.onDecided !== 'function' || offApprovals) return
    offApprovals = opts.approvals.onDecided((entry) => {
      if (!entry || !openNeedIds.has(entry.id)) return
      openNeedIds.delete(entry.id)
      const decision = entry.status === 'approved' ? 'allow_once' : 'deny'
      const note = entry.status === 'approved' ? '' : String(entry.reason || 'denied in CY-Horizon')
      decide(entry.id, decision, note).catch((e) => {
        log(`[loopctrl-sidecar] approval writeback failed (${entry.id}): ${e.message}`)
      })
    })
  }

  async function start() {
    if (ready) return ready
    closing = false
    await startEventServer()
    wireApprovalsBridge()

    const args = [
      'daemon',
      '--http', '127.0.0.1:0',
      '--control-addr', '127.0.0.1:0',
      '--mirror',
      '--mirror-addr', '127.0.0.1:0',
      '--mirror-embed',
      '--approval-mode', 'external',
      '--print-ready',
      '--events-url', `http://127.0.0.1:${eventPort}/events`,
      '--events-token', eventToken,
    ]
    if (opts.fake) args.push('--fake')
    if (opts.policy) args.push('--policy', String(opts.policy))
    if (opts.dataDir) args.push('--data-dir', path.resolve(String(opts.dataDir)))
    if (opts.record) args.push('--record')
    if (opts.relayUrl) args.push('--relay-url', String(opts.relayUrl))
    if (opts.relayToken) args.push('--relay-token', String(opts.relayToken))
    if (Array.isArray(opts.extraArgs)) args.push(...opts.extraArgs.map(String))

    const proc = spawn(binary, args, {
      stdio: ['ignore', 'pipe', 'pipe'],
      windowsHide: true,
      env: { ...process.env, ...(opts.env || {}) },
    })
    child = proc

    ready = await new Promise((resolve, reject) => {
      let stdoutBuf = ''
      let stderrBuf = ''
      let settled = false
      const finish = (err, val) => {
        if (settled) return
        settled = true
        clearTimeout(timer)
        if (err) reject(err)
        else resolve(val)
      }
      const timer = setTimeout(() => finish(new Error(`loopctrl-desktop start timeout: ${stderrBuf}`)), startTimeoutMs)

      proc.stderr.on('data', (d) => { stderrBuf += d.toString('utf8') })
      proc.stdout.on('data', (d) => {
        stdoutBuf += d.toString('utf8')
        const idx = stdoutBuf.indexOf('\n')
        if (idx >= 0) {
          const line = stdoutBuf.slice(0, idx).trim()
          try {
            const parsed = JSON.parse(line)
            if (!parsed || !parsed.ready) return finish(new Error(`unexpected ready payload: ${line}`))
            finish(null, parsed)
          } catch (e) {
            finish(new Error(`invalid ready json (${line}): ${e.message}`))
          }
        }
      })
      proc.once('error', (err) => finish(err))
      proc.once('exit', (code) => {
        if (!settled) finish(new Error(`loopctrl-desktop exited early (${code}): ${stderrBuf}`))
      })
    })

    return ready
  }

  async function stop() {
    closing = true
    if (offApprovals) {
      offApprovals()
      offApprovals = null
    }
    openNeedIds.clear()

    const proc = child
    child = null
    ready = null

    if (proc && proc.exitCode === null && proc.signalCode === null) {
      await new Promise((resolve) => {
        const timer = setTimeout(() => {
          try { proc.kill('SIGKILL') } catch {}
          resolve()
        }, shutdownMs)
        proc.once('exit', () => { clearTimeout(timer); resolve() })
        try { proc.kill('SIGTERM') } catch { clearTimeout(timer); resolve() }
      })
    }
    if (eventServer) {
      const srv = eventServer
      eventServer = null
      await new Promise((resolve) => srv.close(() => resolve()))
    }
  }

  function requireReady() {
    if (!ready) throw new Error('loopctrl-desktop sidecar is not running')
    return ready
  }

  async function controlReq(method, route, body) {
    const r = requireReady()
    const res = await fetchFn(r.control_url + route, {
      method,
      headers: {
        authorization: `Bearer ${r.control_token}`,
        ...(body !== undefined ? { 'content-type': 'application/json' } : {}),
      },
      ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
    })
    const data = await res.json().catch(() => ({}))
    if (!res.ok) {
      throw new Error(data.error || `control ${method} ${route} failed (${res.status})`)
    }
    return data
  }

  async function callMcp(toolName, args = {}) {
    const r = requireReady()
    const payload = {
      jsonrpc: '2.0',
      id: crypto.randomUUID(),
      method: 'tools/call',
      params: { name: toolName, arguments: args },
    }
    const res = await fetchFn(r.mcp_url, {
      method: 'POST',
      headers: {
        'content-type': 'application/json',
        accept: 'application/json, text/event-stream',
        authorization: `Bearer ${r.mcp_token}`,
      },
      body: JSON.stringify(payload),
    })
    const data = await res.json()
    if (data.error) throw new Error(data.error.message || 'mcp error')
    return data.result
  }

  async function decide(id, decision, note = '') {
    return controlReq('POST', `/api/v1/needs/${encodeURIComponent(id)}/decide`, { decision, note })
  }

  return {
    start,
    stop,
    status: () => ({ running: Boolean(ready) && !closing, ready }),
    getMirrorUrls: () => {
      const r = requireReady()
      return { viewUrl: r.mirror_view_url || null, controlUrl: r.mirror_control_url || null }
    },
    devices: () => controlReq('GET', '/api/v1/devices'),
    tasks: () => controlReq('GET', '/api/v1/tasks'),
    needs: () => controlReq('GET', '/api/v1/needs'),
    history: () => controlReq('GET', '/api/v1/history'),
    decide,
    takeOver: (deviceId) => controlReq('POST', `/api/v1/devices/${encodeURIComponent(deviceId)}/takeover`),
    handBack: (deviceId, note = '') => controlReq('POST', `/api/v1/devices/${encodeURIComponent(deviceId)}/handback`, { note }),
    stopDevice: (deviceId) => controlReq('POST', `/api/v1/devices/${encodeURIComponent(deviceId)}/stop`),
    stopAll: () => controlReq('POST', '/api/v1/stop-all'),
    callMcp,
  }
}

module.exports = { createLoopCtrlSidecar }
