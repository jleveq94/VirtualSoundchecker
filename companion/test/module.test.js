import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import net from 'node:net'
import test from 'node:test'
import { Client } from '../src/client.js'
import { presets } from '../src/presets.js'
import { OFFLINE, clock, variableDefinitions, variableValues } from '../src/state.js'

const state = { ...OFFLINE, type: 'state', phase: 'recording', health: 'ok', message: 'Ready', title: 'Sunday', elapsed: 3725.4, copies: 2, hoursLeft: 12.34, channels: [{ name: 'Kick', db: -12.4, clip: false }] }
const wait = async (f) => { for (let i = 0; i < 300; i++) { if (f()) return; await new Promise((r) => setTimeout(r, 10)) } assert.fail('timed out') }

function client(port, extra = {}) {
	const log = { status: [], states: [], errors: [] }
	const c = new Client({ host: '127.0.0.1', port, retryMs: 30, silenceMs: 200, onState: (s) => log.states.push(s), onStatus: (s) => log.status.push(s), onError: (e) => log.errors.push(e), ...extra })
	return { c, log }
}
const listen = (fn) => new Promise((r) => { const s = net.createServer(fn); s.listen(0, '127.0.0.1', () => r(s)) })

test('variables', () => {
	assert.equal(clock(3725.4), '1:02:05')
	const v = variableValues(state)
	assert.equal(v.elapsed, '1:02:05'); assert.equal(v.ch_1_db, -12); assert.equal(v.remaining, '')
	const ids = new Set(variableDefinitions(state.channels).map((d) => d.variableId))
	for (const k of Object.keys(v)) assert.ok(ids.has(k), k)
	variableValues(OFFLINE)
})

test('presets only use actions and feedbacks that exist', () => {
	const main = readFileSync(new URL('../src/main.js', import.meta.url), 'utf8')
	for (const p of Object.values(presets())) {
		for (const s of p.steps) for (const set of Object.values(s)) for (const a of set.actions ?? set) assert.match(main, new RegExp(`\\t${a.actionId}: `))
		for (const f of p.feedbacks) assert.match(main, new RegExp(`\\t${f.feedbackId}: `))
	}
})

test('handles split lines, sends hello, reconnects after a drop', async () => {
	const got = []; let conns = 0
	const srv = await listen((s) => {
		conns++; s.on('error', () => {}); s.on('data', (d) => got.push(...d.toString().trim().split('\n').map(JSON.parse)))
		const l = JSON.stringify(state) + '\n'; s.write(l.slice(0, 20)); setTimeout(() => s.write(l.slice(20)), 10)
		if (conns === 1) setTimeout(() => s.destroy(), 60)
	})
	const { c, log } = client(srv.address().port, { passcode: 'pw' })
	await wait(() => conns >= 2 && log.states.length >= 2)
	assert.deepEqual(got[0], { cmd: 'hello', passcode: 'pw' })
	assert.ok(log.status.includes('disconnected'))
	c.close(); srv.close()
})

test('a silent link counts as down', async () => {
	const socks = []; const srv = await listen((s) => { socks.push(s); s.on('error', () => {}); s.write(JSON.stringify(state) + '\n') })
	const { c, log } = client(srv.address().port)
	await wait(() => log.status.includes('disconnected'))
	c.close(); socks.forEach((s) => s.destroy()); srv.close()
})

test('reports a wrong passcode', async () => {
	const srv = await listen((s) => { s.on('error', () => {}); s.on('data', () => s.end('{"type":"reply","ok":false,"error":"Wrong or missing passcode."}\n')) })
	const { c, log } = client(srv.address().port)
	await wait(() => log.status.includes('rejected'))
	c.close(); srv.close()
})
