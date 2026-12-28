// Drives the built app the way Companion does, then kills it mid-recording to prove it comes back.
//   node scripts/e2e.mjs "dist/Virtual Soundchecker.app"
import { execFileSync, spawnSync } from 'node:child_process'
import { existsSync, mkdtempSync, readFileSync, readdirSync, statSync, writeFileSync } from 'node:fs'
import { homedir, tmpdir } from 'node:os'
import path from 'node:path'
import { Client } from '../companion/src/client.js'

const app = path.resolve(process.argv[2])
const dir = mkdtempSync(path.join(tmpdir(), 'vsc-e2e-'))
const port = 18765, main = path.join(dir, 'main'), spare = path.join(dir, 'spare')
const channels = (n, name) => Array.from({ length: n }, (_, i) => ({ id: crypto.randomUUID().toUpperCase(), name: `${name} ${i + 1}`, input: i + 1, output: i + 1, armed: true }))
const project = (name, setup, recording) => {
	const file = path.join(dir, `${name}.vscproject`)
	writeFileSync(file, JSON.stringify({ kind: 'virtual-soundchecker-project', version: 1, setup, recording }))
	return file
}
const setup = { deviceUID: 'demo-console', deviceName: 'Demo Console', primaryFolder: main, channels: channels(32, 'Ch') }
writeFileSync(path.join(dir, 'settings.json'), JSON.stringify({
	...setup, projectPath: project('Sunday', setup), backupFolder: spare, remotePort: port, remotePasscode: 'e2e',
	schedule: [{ id: crypto.randomUUID().toUpperCase(), name: 'Far away', enabled: false, weekdays: [1], startMinute: 530, stopMinute: 630 }],
}))
const pid = () => spawnSync('pgrep', ['-f', 'MacOS/VirtualSoundcheck$']).stdout.toString().trim().split('\n').filter(Boolean).map(Number)[0]
const sleep = (ms) => new Promise((r) => setTimeout(r, ms))
let state = null, errors = [], drops = 0
async function until(what, f, ms = 30000) {
	const end = Date.now() + ms
	while (Date.now() < end) { if (state && f(state)) { console.log('ok  ', what); return } await sleep(50) }
	throw new Error(`timed out: ${what}; state=${JSON.stringify(state)?.slice(0, 400)} errors=${errors}`)
}
execFileSync('open', ['-n', '--env', 'VSC_DEMO=1', '--env', `VSC_SUPPORT_DIR=${dir}`, app])
const c = new Client({ host: '127.0.0.1', port, passcode: 'e2e', retryMs: 300, onState: (s) => (state = s), onStatus: (s) => { if (s === 'disconnected') { state = null; drops++ } }, onError: (e) => errors.push(e) })
try {
	await until('app is up and healthy', (s) => s.deviceConnected && s.channels.length === 32)
	c.send({ cmd: 'record', title: 'E2E' })
	await until('recording two copies', (s) => s.phase === 'recording' && s.copies === 2)
	await until('meters move', (s) => s.channels.some((x) => x.db > -40))
	await sleep(4000)
	c.send({ cmd: 'marker', name: 'Song 2' })
	await until('marker', (s) => s.markers === 1)
	const first = pid()
	const t = Date.now(), before = drops
	process.kill(first, 'SIGKILL')
	while (drops === before) await sleep(5)      // ignore states still in flight from the old process
	await until('came back and resumed recording after SIGKILL', (s) => s.phase === 'recording' && s.title === 'E2E')
	console.log(`     recording again ${((Date.now() - t) / 1000).toFixed(1)} s after the crash`)
	if (pid() === first) throw new Error('same process?')
	await sleep(2000)
	c.send({ cmd: 'stop' })
	await until('stopped', (s) => s.phase === 'idle' || s.phase === 'paused')
	const list = readdirSync(main).map((f) => ({ f, i: JSON.parse(readFileSync(path.join(main, f, 'session.json'))) }))
	const status = list.map((x) => x.i.status).sort().join()
	if (status !== 'complete,recovered') throw new Error(`unexpected sessions: ${status}`)
	for (const { f, i } of list) {
		if (i.droppedFrames) throw new Error('dropped frames')
		for (const t of i.tracks) {
			const h = readFileSync(path.join(main, f, t.file)), bytes = statSync(path.join(main, f, t.file)).size - 80
			if (h.readUInt32LE(76) !== i.frames * 3 && i.status === 'complete') throw new Error('bad header')
			if (h.readUInt32LE(76) > bytes || bytes < 48000 * 3) throw new Error(`bad length ${bytes}`)
		}
		console.log(`ok   ${i.status}: ${i.tracks.length} tracks, ${(i.frames / 48000).toFixed(1)} s`)
	}
	c.send({ cmd: 'play_latest' })
	await until('playing', (s) => s.phase === 'playing' && s.playback.position > 0.3)
	c.send({ cmd: 'record' })
	await until('recording interrupts playback', (s) => s.phase === 'recording' && !s.playback)
	c.send({ cmd: 'stop' }); await until('stopped', (s) => s.phase === 'idle' || s.phase === 'paused')
	await until('that recording is on the timeline', (s) => s.playback && s.playback.title !== 'E2E')
	const take = path.join(main, readdirSync(main).sort()[0])
	execFileSync('open', ['-a', app, project('Youth', { ...setup, channels: channels(3, 'Youth') }, take)])
	await until('opened another project', (s) => s.channels.length === 3 && s.channels[0].name === 'Youth 1')
	await until('with its recording on the timeline', (s) => s.playback && s.playback.title === 'E2E')
	await sleep(1000)
	const now = JSON.parse(readFileSync(path.join(dir, 'settings.json')))
	if (path.basename(now.projectPath) !== 'Youth.vscproject' || now.schedule.length !== 1 || now.backupFolder !== spare || now.remotePasscode !== 'e2e') throw new Error('opening a project changed the wrong settings')
	console.log('ok   schedule, backup and remote settings kept')
	const p = pid(); process.kill(p, 'SIGKILL'); await sleep(4000)
	const reopen = async () => { state = null; execFileSync('open', ['-n', '--env', 'VSC_DEMO=1', '--env', `VSC_SUPPORT_DIR=${dir}`, app]); await until('reopened', (s) => s.deviceConnected) }
	if (pid()) throw new Error('relaunched although nothing was recording')
	console.log('ok   stays closed when nothing was recording')
	await reopen()
	spawnSync('osascript', ['-e', 'tell application id "com.virtualsoundcheck.recorder" to quit'], { timeout: 15000 })
	for (let i = 0; i < 100 && pid(); i++) await sleep(100)
	if (pid()) throw new Error('did not quit when asked')
	console.log('ok   quits normally')
	console.log('end-to-end passed')
} catch (e) {
	console.log('::error::' + e.message)
	if (existsSync(path.join(dir, 'events.log'))) console.log(readFileSync(path.join(dir, 'events.log'), 'utf8'))
	await sleep(5000)      // macOS writes crash reports a little later
	const reports = path.join(homedir(), 'Library/Logs/DiagnosticReports')
	for (const f of existsSync(reports) ? readdirSync(reports).filter((f) => f.startsWith('VirtualSoundcheck')).slice(0, 2) : []) {
		const text = readFileSync(path.join(reports, f), 'utf8'), r = JSON.parse(text.slice(text.indexOf('\n')))
		console.log(f, JSON.stringify({ exception: r.exception, termination: r.termination, asi: r.asi }))
		const t = r.threads[r.faultingThread]
		console.log('thread', r.faultingThread, t.name ?? t.queue ?? '')
		for (const x of t.frames.slice(0, 25)) console.log('  frame', r.usedImages[x.imageIndex]?.name, x.symbol ?? x.imageOffset, x.sourceFile ?? '', x.sourceLine ?? '')
	}
	process.exitCode = 1
} finally { c.close(); const p = pid(); if (p) process.kill(p, 'SIGKILL') }
