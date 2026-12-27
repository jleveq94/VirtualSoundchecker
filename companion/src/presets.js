import { combineRgb } from '@companion-module/base'
import { LOGO, MARK, MARK_WHITE } from './brand.js'

const color = combineRgb(255, 255, 255)
const bg = combineRgb(28, 29, 32)
const on = (feedbackId, r, g, b, options = {}, style = {}) => ({ feedbackId, options, style: { bgcolor: combineRgb(r, g, b), color, ...style } })

const button = (category, name, text, down, feedbacks = [], size = '14') => ({
	type: 'button', category, name,
	style: { text, size, color, bgcolor: bg },
	steps: [{ down: down.map(([actionId, options = {}]) => ({ actionId, options })), up: [] }],
	feedbacks,
})

export const presets = (label = 'virtual-soundcheck') => {
	const v = (id) => `$(${label}:${id})`
	const phase = button('Virtual Soundchecker', 'Logo with state', v('phase'), [], [
		on('recording', 205, 45, 28, {}, { png64: MARK_WHITE }),
		on('not_saving', 200, 110, 0, {}, { png64: MARK_WHITE }),
	])
	const logo = button('Virtual Soundchecker', 'Logo', '', [])
	return {
		logo: { ...logo, style: { ...logo.style, png64: LOGO, pngalignment: 'center:center', show_topbar: false } },
		logo_state: { ...phase, style: { ...phase.style, png64: MARK, pngalignment: 'center:top', alignment: 'center:bottom', show_topbar: false } },
		record: {
			...button('Recording', 'Record (hold to stop)', `REC\\n${v('elapsed')}`, [], [
				on('recording', 205, 45, 28),
				on('not_saving', 200, 110, 0, {}, { text: 'NOT\\nSAVING' }),
			]),
			// Starting while already recording does nothing, so one press is always safe.
			steps: [{
				down: [{ actionId: 'record', options: { title: '' } }],
				up: [],
				1000: { options: { runWhileHeld: true }, actions: [{ actionId: 'stop_held', options: {} }] },
			}],
		},
		marker: button('Recording', 'Add marker', `MARK\\n${v('markers')}`, [['marker', { name: '' }]]),
		extend: button('Recording', 'Extend 15 minutes', `+15 MIN\\n${v('remaining')}`, [['extend', { minutes: 15 }]]),
		status: button('Recording', 'Status', v('message'), [], [on('healthy', 0, 130, 50), on('warning', 200, 110, 0), on('problem', 205, 45, 28)], 'auto'),
		next: button('Recording', 'Next service', `${v('next_name')}\\n${v('next_time')}`, [], [], 'auto'),
		disk: button('Recording', 'Disk space', `DISK\\n${v('hours_left')} h`, []),
		play_latest: button('Playback', 'Play latest recording', 'PLAY\\nLATEST', [['play_latest']], [on('playing', 0, 130, 50)]),
		play_pause: button('Playback', 'Play or pause', `PLAY\\n${v('playback_position')}`, [['play_pause']], [on('playing', 0, 130, 50)]),
		previous: button('Playback', 'Previous marker', 'PREV\\nMARKER', [['previous_marker']]),
		next_marker: button('Playback', 'Next marker', 'NEXT\\nMARKER', [['next_marker']]),
		loop: button('Playback', 'Loop', 'LOOP', [['toggle_loop']], [on('looping', 0, 130, 50)]),
		back: button('Playback', 'Back 10 seconds', '-10 s', [['skip', { seconds: -10 }]]),
		...Object.fromEntries(Array.from({ length: 8 }, (_, i) => i + 1).map((n) => [
			`marker_${n}`, button('Playback', `Go to marker ${n}`, `GO TO\\nMARKER ${n}`, [['go_to_marker', { number: n }]]),
		])),
		...Object.fromEntries(Array.from({ length: 32 }, (_, i) => i + 1).map((n) => [
			`signal_${n}`,
			button('Channel signal', `Channel ${n}`, `${v(`ch_${n}_name`)}\\n${v(`ch_${n}_db`)}`, [], [
				on('signal', 0, 130, 50, { channel: n, level: -50 }),
				on('clip', 205, 45, 28, { channel: n }),
			]),
		])),
	}
}
