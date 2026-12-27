// Runs the module as Companion does: a child process spoken to over IPC, with a stand-in recorder.
// MODULE_DIR selects an unpacked package instead of the source tree.
import assert from 'node:assert/strict'
import { fork } from 'node:child_process'
import net from 'node:net'
import path from 'node:path'
import test from 'node:test'
import { OFFLINE } from '../src/state.js'

const root = process.env.MODULE_DIR ? path.resolve(process.env.MODULE_DIR) : path.resolve(import.meta.dirname, '..')
const entry = process.env.MODULE_DIR ? path.join(root, 'main.js') : path.join(root, 'src/main.js')

test('registers, reports state and sends commands', { timeout: 20000 }, async () => {
	const got = []
	let phase = 'idle', elapsed = 0, sinceStart = 0
	const srv = net.createServer((s) => {
		s.on('error', () => {})
		s.on('data', (d) => got.push(...d.toString().trim().split('\n').map((l) => JSON.parse(l))))
		const t = setInterval(() => s.write(JSON.stringify({ ...OFFLINE, type: 'state', phase, elapsed, sinceStart, health: 'ok', message: 'Ready', channels: [{ name: 'Kick', db: -9, clip: false }] }) + '\n'), 50)
		s.on('close', () => clearInterval(t))
	})
	await new Promise((r) => srv.listen(0, '127.0.0.1', r))
	const child = fork(entry, [], { env: { ...process.env, CONNECTION_ID: 'c1', VERIFICATION_TOKEN: 't', MODULE_MANIFEST: path.join(root, 'companion/manifest.json') }, silent: true })
	let output = ''
	child.stderr.on('data', (d) => (output += d)); child.stdout.on('data', (d) => (output += d))
	const calls = {}, values = {}, waiting = new Map()
	let next = 1
	const call = (name, payload) => new Promise((res, rej) => { waiting.set(next, [res, rej]); child.send({ direction: 'call', name, payload: JSON.stringify(payload), callbackId: next++ }) })
	child.on('message', (m) => {
		const data = m.payload ? JSON.parse(m.payload) : undefined
		if (m.direction === 'response') { const [res, rej] = waiting.get(m.callbackId); return m.success ? res(data) : rej(new Error(data.message)) }
		;(calls[m.name] ??= []).push(data)
		if (m.name === 'setVariableValues') for (const v of data.newValues) values[v.id] = v.value
		if (m.callbackId) child.send({ direction: 'response', callbackId: m.callbackId, success: true, payload: m.name === 'parseVariablesInString' ? JSON.stringify({ text: data.text, variableIds: [] }) : '{}' })
	})
	const until = async (what, f) => { for (let i = 0; i < 400; i++) { if (f()) return; await new Promise((r) => setTimeout(r, 20)) } assert.fail(`${what}\n${output}\n${JSON.stringify({ status: calls['set-status'], log: calls['log-message'], got }).slice(0, 1500)}`) }
	const press = (actionId, options = {}) => call('executeAction', { action: { id: 'a', controlId: 'b', actionId, options, upgradeIndex: null, disabled: false }, surfaceId: undefined })
	try {
		await until('registers', () => calls.register)
		await call('init', { label: 'vsc', isFirstInit: false, config: { host: '127.0.0.1', port: String(srv.address().port), passcode: '' }, secrets: {}, lastUpgradeIndex: -1, feedbacks: {}, actions: {} })
		await until('connects', () => calls['set-status']?.some((s) => s.status === 'ok'))
		await until('variables', () => values.ch_1_name === 'Kick' && values.phase === 'idle')
		assert.ok(calls.setActionDefinitions && calls.setFeedbackDefinitions && calls.setPresetDefinitions)
		await press('record', { title: 'Hi' })
		await until('record', () => got.some((m) => m.cmd === 'record' && m.title === 'Hi'))
		phase = 'recording'; elapsed = 11; sinceStart = 1      // 10 s pre-recorded
		await until('recording', () => values.phase === 'recording')
		await press('stop_held')
		elapsed = 60; sinceStart = 50
		await until('later', () => values.elapsed === '0:01:00')
		assert.ok(!got.some((m) => m.cmd === 'stop'), 'holding the button that just started must not stop')
		await press('stop_held')
		await until('stop', () => got.some((m) => m.cmd === 'stop'))
	} finally { child.kill('SIGKILL'); srv.close(); srv.closeAllConnections?.() }
	setTimeout(() => process.exit(process.exitCode ?? 0), 200).unref()
})
