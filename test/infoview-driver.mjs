// Drive a headless Chrome showing the infoview, for lean4-infoview tests.
//
// Usage: node infoview-driver.mjs URL [CHROME]
// Reads one JSON command per line on stdin and prints one JSON reply per
// line on stdout:
//   {"cmd":"eval","code":"..."}                -> {"ok":true,"value":...}
//   {"cmd":"waitFor","code":"...","timeout":ms} -> waits until CODE is truthy
//   {"cmd":"screenshot","file":"..."}          -> saves a PNG of the page
//   {"cmd":"quit"}
// Browser console messages and exceptions go to stderr.

import { spawn } from 'node:child_process'
import { mkdtempSync, readFileSync, existsSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { createInterface } from 'node:readline'

const [url, chrome = 'google-chrome'] = process.argv.slice(2)
const profile = mkdtempSync(join(tmpdir(), 'lean4-infoview-chrome-'))
const browser = spawn(chrome, [
    '--headless=new', '--disable-gpu', '--no-first-run', '--no-default-browser-check',
    // Chrome refuses to run as root with its sandbox (e.g. in containers).
    ...(process.getuid?.() === 0 ? ['--no-sandbox'] : []),
    '--remote-debugging-port=0', `--user-data-dir=${profile}`, '--window-size=900,900', 'about:blank',
], { stdio: ['ignore', 'ignore', 'inherit'] })
browser.on('exit', code => {
    process.stderr.write(`chrome exited with ${code}\n`)
})

const sleep = ms => new Promise(r => setTimeout(r, ms))
function cleanup() {
    try { browser.kill('SIGKILL') } catch {}
    try { rmSync(profile, { recursive: true, force: true }) } catch {}
}
process.on('exit', cleanup)

async function connect() {
    const portFile = join(profile, 'DevToolsActivePort')
    // A cold first start (e.g. in CI) can take a while.
    for (let i = 0; i < 1200 && !existsSync(portFile); i++) await sleep(50)
    if (!existsSync(portFile)) throw new Error('Chrome did not start (no DevToolsActivePort)')
    const port = readFileSync(portFile, 'utf8').split('\n')[0]
    for (let i = 0; i < 100; i++) {
        const pages = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json()
        const page = pages.find(p => p.type === 'page')
        if (page) return new WebSocket(page.webSocketDebuggerUrl)
        await sleep(50)
    }
    throw new Error('page not found')
}

const ws = await connect()
await new Promise(r => ws.addEventListener('open', r, { once: true }))
let nextId = 1
const waiting = new Map()
ws.addEventListener('message', e => {
    const msg = JSON.parse(e.data)
    if (msg.id && waiting.has(msg.id)) {
        waiting.get(msg.id)(msg)
        waiting.delete(msg.id)
    } else if (msg.method === 'Runtime.consoleAPICalled') {
        process.stderr.write(`[console.${msg.params.type}] ` +
            msg.params.args.map(a => a.value ?? a.description).join(' ') + '\n')
    } else if (msg.method === 'Runtime.exceptionThrown') {
        process.stderr.write(`[exception] ${JSON.stringify(msg.params.exceptionDetails)}\n`)
    }
})
function cdp(method, params = {}) {
    const id = nextId++
    ws.send(JSON.stringify({ id, method, params }))
    return new Promise(r => waiting.set(id, r))
}
await cdp('Runtime.enable')
// LEAN4_TEST_CPU_THROTTLE=N slows the page down N times (to reproduce
// slow machines, e.g. CI), before the infoview starts loading.
const throttle = Number(process.env.LEAN4_TEST_CPU_THROTTLE ?? 1)
if (throttle > 1) await cdp('Emulation.setCPUThrottlingRate', { rate: throttle })
await cdp('Page.enable')
await cdp('Page.navigate', { url })

async function evaluate(code) {
    const r = await cdp('Runtime.evaluate', { expression: code, awaitPromise: true, returnByValue: true })
    if (r.result?.exceptionDetails) throw new Error(r.result.exceptionDetails.exception?.description ?? 'error')
    return r.result?.result?.value
}

const reply = obj => process.stdout.write(JSON.stringify(obj) + '\n')
reply({ ok: true, ready: true })

for await (const line of createInterface({ input: process.stdin })) {
    if (!line.trim()) continue
    const command = JSON.parse(line)
    try {
        if (command.cmd === 'quit') break
        if (command.cmd === 'eval') {
            reply({ ok: true, value: await evaluate(command.code) })
        } else if (command.cmd === 'waitFor') {
            const deadline = Date.now() + (command.timeout ?? 30000)
            let value
            while (!(value = await evaluate(command.code).catch(() => undefined)) && Date.now() < deadline)
                await sleep(100)
            reply(value ? { ok: true, value } : { ok: false, error: 'timeout', code: command.code })
        } else if (command.cmd === 'screenshot') {
            const shot = await cdp('Page.captureScreenshot', { format: 'png' })
            writeFileSync(command.file, Buffer.from(shot.result.data, 'base64'))
            reply({ ok: true })
        } else {
            reply({ ok: false, error: `unknown command ${command.cmd}` })
        }
    } catch (err) {
        reply({ ok: false, error: String(err) })
    }
}
cleanup()
process.exit(0)
