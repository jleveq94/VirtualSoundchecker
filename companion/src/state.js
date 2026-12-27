export const clock = (s) => {
	s = Math.max(0, Math.floor(s ?? 0))
	const p = (n) => String(n).padStart(2, '0')
	return `${Math.floor(s / 3600)}:${p(Math.floor(s / 60) % 60)}:${p(s % 60)}`
}

export const variableDefinitions = (channels) => [
	{ variableId: 'phase', name: 'State (idle, waiting, recording, finishing, playing, paused, offline)' },
	{ variableId: 'health', name: 'Health (ok, warning, problem)' },
	{ variableId: 'message', name: 'Most important message' },
	{ variableId: 'title', name: 'Recording title' },
	{ variableId: 'elapsed', name: 'Recording time' },
	{ variableId: 'remaining', name: 'Time until scheduled stop' },
	{ variableId: 'copies', name: 'Copies being written' },
	{ variableId: 'markers', name: 'Markers in this recording' },
	{ variableId: 'hours_left', name: 'Hours of disk space left' },
	{ variableId: 'device', name: 'Audio device' },
	{ variableId: 'next_name', name: 'Next service' },
	{ variableId: 'next_time', name: 'Next service start' },
	{ variableId: 'playback_title', name: 'Playback title' },
	{ variableId: 'playback_position', name: 'Playback position' },
	{ variableId: 'playback_length', name: 'Playback length' },
	...channels.flatMap((_, i) => [
		{ variableId: `ch_${i + 1}_name`, name: `Channel ${i + 1} name` },
		{ variableId: `ch_${i + 1}_db`, name: `Channel ${i + 1} level (dB)` },
	]),
]

export function variableValues(s) {
	const v = {
		phase: s.phase,
		health: s.health,
		message: s.message,
		title: s.title,
		elapsed: clock(s.elapsed),
		remaining: s.remaining == null ? '' : clock(s.remaining),
		copies: s.copies,
		markers: s.markers,
		hours_left: s.hoursLeft == null ? '' : s.hoursLeft > 99 ? '99+' : s.hoursLeft.toFixed(1),
		device: s.device,
		next_name: s.next?.name ?? '',
		next_time: s.next
			? new Date(s.next.start).toLocaleString([], { weekday: 'short', hour: 'numeric', minute: '2-digit' })
			: '',
		playback_title: s.playback?.title ?? '',
		playback_position: clock(s.playback?.position),
		playback_length: clock(s.playback?.length),
	}
	s.channels.forEach((c, i) => {
		v[`ch_${i + 1}_name`] = c.name
		v[`ch_${i + 1}_db`] = Math.round(c.db)
	})
	return v
}

export const OFFLINE = {
	phase: 'offline', health: 'problem', message: 'App not connected', title: '', elapsed: 0, sinceStart: 0, copies: 0, markers: 0,
	device: '', deviceConnected: false, channels: [],
}

/** True while someone expects a recording, even if audio is not arriving. */
export const wantsRecording = (s) => s.phase === 'recording' || s.phase === 'waiting'
