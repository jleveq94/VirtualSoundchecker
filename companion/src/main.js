import { InstanceBase, InstanceStatus, Regex, combineRgb, runEntrypoint } from '@companion-module/base'
import { Client } from './client.js'
import { OFFLINE, variableDefinitions, variableValues, wantsRecording } from './state.js'
import { presets } from './presets.js'

const WHITE = combineRgb(255, 255, 255)
const RED = combineRgb(205, 45, 28)
const AMBER = combineRgb(200, 110, 0)
const GREEN = combineRgb(0, 130, 50)

class VirtualSoundcheck extends InstanceBase {
	state = OFFLINE

	async init(config) {
		this.setActionDefinitions(this.actions())
		this.setFeedbackDefinitions(this.feedbacks())
		this.setPresetDefinitions(presets(this.label))
		this.apply(OFFLINE, true)
		await this.configUpdated(config)
	}

	async destroy() {
		this.client?.close()
	}

	async configUpdated(config) {
		this.client?.close()
		if (!config.host || !config.port) return this.updateStatus(InstanceStatus.BadConfig, 'Enter the address of the Mac')
		this.client = new Client({
			host: config.host,
			port: Number(config.port),
			passcode: config.passcode,
			onState: (s) => this.apply(s),
			onError: (e) => this.log('warn', e),
			onStatus: (status, detail) => {
				if (status === 'ok') return this.updateStatus(InstanceStatus.Ok)
				if (status === 'connecting') return this.updateStatus(InstanceStatus.Connecting)
				this.apply(OFFLINE)
				this.updateStatus(status === 'rejected' ? InstanceStatus.AuthenticationFailure : InstanceStatus.ConnectionFailure, detail)
			},
		})
	}

	getConfigFields() {
		return [
			{ type: 'static-text', id: 'about', label: 'Virtual Soundchecker', width: 12, value: 'Turn on "Allow remote control" in the app, under Settings, then enter the address of the Mac it runs on.' },
			{ type: 'textinput', id: 'host', label: 'Mac address', width: 6, default: '127.0.0.1' },
			{ type: 'textinput', id: 'port', label: 'Port', width: 3, default: '8765', regex: Regex.PORT },
			{ type: 'textinput', id: 'passcode', label: 'Passcode (if set in the app)', width: 6, default: '' },
		]
	}

	apply(state, force = false) {
		const channelsChanged = force || state.channels.length !== this.state.channels.length
		this.state = state
		if (channelsChanged) this.setVariableDefinitions(variableDefinitions(state.channels))
		this.setVariableValues(variableValues(state))
		this.checkFeedbacks()
	}

	command(cmd, extra = {}) {
		if (!this.client?.send({ cmd, ...extra })) this.log('error', `Not connected: "${cmd}" was not sent`)
	}

	actions() {
		const simple = (name, cmd) => ({ name, options: [], callback: () => this.command(cmd) })
		const text = (id, label) => ({ type: 'textinput', id, label, default: '', useVariables: true })
		return {
			record: {
				name: 'Record: start',
				options: [text('title', 'Title (optional)')],
				callback: async (a, ctx) => this.command('record', { title: await ctx.parseVariablesInString(a.options.title ?? '') }),
			},
			stop: simple('Record: stop', 'stop'),
			stop_held: {
				// For a button that starts on press and stops on hold: holding it to start must not stop it again.
				name: 'Record: stop, unless it only just started',
				options: [],
				callback: () => {
					if (wantsRecording(this.state) && (this.state.sinceStart ?? 0) >= 5) this.command('stop')
				},
			},
			marker: {
				name: 'Record: add marker',
				options: [text('name', 'Name (optional)')],
				callback: async (a, ctx) => this.command('marker', { name: await ctx.parseVariablesInString(a.options.name ?? '') }),
			},
			extend: {
				name: 'Record: move scheduled stop',
				options: [{ type: 'number', id: 'minutes', label: 'Minutes', default: 15, min: -600, max: 600 }],
				callback: (a) => this.command('extend', { minutes: Math.round(Number(a.options.minutes)) }),
			},
			load_latest: simple('Playback: load latest recording', 'load_latest'),
			play_latest: simple('Playback: play latest recording', 'play_latest'),
			play_pause: simple('Playback: play or pause', 'play_pause'),
			play: simple('Playback: play', 'play'),
			pause: simple('Playback: pause', 'pause'),
			skip: {
				name: 'Playback: skip',
				options: [{ type: 'number', id: 'seconds', label: 'Seconds (negative goes back)', default: 10, min: -3600, max: 3600 }],
				callback: (a) => this.command('skip', { seconds: Number(a.options.seconds) }),
			},
			next_marker: simple('Playback: next marker', 'next_marker'),
			previous_marker: simple('Playback: previous marker', 'previous_marker'),
			go_to_marker: {
				name: 'Playback: go to marker number',
				options: [{ type: 'number', id: 'number', label: 'Marker', default: 1, min: 1, max: 999 }],
				callback: (a) => this.command('go_to_marker', { number: Math.round(Number(a.options.number)) }),
			},
			toggle_loop: simple('Playback: toggle loop', 'toggle_loop'),
			unload: simple('Playback: close recording', 'unload'),
		}
	}

	feedbacks() {
		const flag = (name, bgcolor, callback, options = []) => ({
			type: 'boolean', name, defaultStyle: { bgcolor, color: WHITE }, options, callback,
		})
		const channel = { type: 'number', id: 'channel', label: 'Channel', default: 1, min: 1, max: 512 }
		return {
			recording: flag('Recording and saving audio', RED, () => this.state.phase === 'recording'),
			not_saving: flag('Should be recording but is not', AMBER, () => this.state.phase === 'waiting'),
			playing: flag('Playing', GREEN, () => this.state.phase === 'playing'),
			looping: flag('Loop is on', GREEN, () => !!this.state.playback?.loop),
			problem: flag('Status needs attention', RED, () => this.state.health === 'problem'),
			warning: flag('Status has a warning', AMBER, () => this.state.health === 'warning'),
			healthy: flag('Status is good', GREEN, () => this.state.health === 'ok'),
			signal: flag('Channel has signal', GREEN, (f) => (this.state.channels[f.options.channel - 1]?.db ?? -100) >= f.options.level, [
				channel,
				{ type: 'number', id: 'level', label: 'Above (dB)', default: -50, min: -90, max: 0 },
			]),
			clip: flag('Channel has clipped', RED, (f) => !!this.state.channels[f.options.channel - 1]?.clip, [channel]),
			record_wanted: flag('A recording is in progress or pending', RED, () => wantsRecording(this.state)),
		}
	}
}

runEntrypoint(VirtualSoundcheck, [])
