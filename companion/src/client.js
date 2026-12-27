import net from 'node:net'

/**
 * Newline-delimited JSON over TCP, reconnecting for ever.
 * A link that goes quiet is treated as down: the app sends its state four times a second.
 */
export class Client {
	constructor({ host, port, passcode, onState, onStatus, onError, retryMs = 2000, silenceMs = 5000 }) {
		Object.assign(this, { host, port, passcode, onState, onStatus, onError, retryMs, silenceMs })
		this.closed = false
		this.connect()
	}

	connect() {
		if (this.closed) return
		this.buffer = ''
		this.rejected = null
		this.onStatus('connecting')
		const s = (this.socket = net.connect({ host: this.host, port: this.port }))
		s.setEncoding('utf8')
		s.setNoDelay(true)
		s.setTimeout(this.silenceMs, () => s.destroy(new Error('No response')))
		s.on('connect', () => this.send({ cmd: 'hello', passcode: this.passcode || undefined }))
		s.on('data', (d) => this.receive(d))
		s.on('error', (e) => (this.lastError = e.message))
		s.on('close', () => {
			this.ready = false
			if (this.closed) return
			this.onStatus(this.rejected ? 'rejected' : 'disconnected', this.rejected || this.lastError)
			this.lastError = undefined
			this.retry = setTimeout(() => this.connect(), this.retryMs)
		})
	}

	receive(text) {
		this.buffer += text
		let nl
		while ((nl = this.buffer.indexOf('\n')) >= 0) {
			const line = this.buffer.slice(0, nl)
			this.buffer = this.buffer.slice(nl + 1)
			let m
			try {
				m = JSON.parse(line)
			} catch {
				continue
			}
			if (m.type === 'state') {
				if (!this.ready) {
					this.ready = true
					this.onStatus('ok')
				}
				this.onState(m)
			} else if (m.type === 'reply' && !m.ok) {
				if (!this.ready) this.rejected = m.error
				this.onError(m.error)
			}
		}
	}

	send(message) {
		if (!this.socket?.writable) return false
		this.socket.write(JSON.stringify(message) + '\n')
		return true
	}

	close() {
		this.closed = true
		clearTimeout(this.retry)
		this.socket?.destroy()
	}
}
