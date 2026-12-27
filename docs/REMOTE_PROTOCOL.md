# Remote protocol

TCP, port 8765 by default. Each message is one JSON object on one line ending in `\n`. By default the app listens only on `127.0.0.1`.

If a passcode is set, the first message must be `{"cmd":"hello","passcode":"..."}`. A wrong passcode, or any line that is not valid JSON, closes the connection.

## Commands

`id` is optional and is copied into the reply.

| `cmd` | Fields | Effect |
|---|---|---|
| `record` | `title` | Start recording. Does nothing if already recording. |
| `stop` | | Stop recording. A service in progress will not start again by itself. |
| `marker` | `name` | Mark this moment. |
| `extend` | `minutes` | Move the scheduled stop. Negative values bring it forward. |
| `load_latest`, `play_latest` | | Open, or open and play, the newest recording. |
| `play`, `pause`, `play_pause`, `unload` | | Playback. Refused while recording. |
| `seek` | `seconds` | Go to a position. |
| `skip` | `seconds` | Move by an amount. Negative values go back. |
| `go_to_marker` | `number` | Go to a marker, counting from 1 in time order. |
| `next_marker`, `previous_marker`, `toggle_loop` | | |
| `ping` | | |

Reply: `{"type":"reply","id":1,"ok":true}` or `{"type":"reply","id":1,"ok":false,"error":"..."}`. A successful reply to `record` means the request was accepted. Wait for `phase` to become `recording` to know audio is reaching disk.

## State

Sent four times a second:

```json
{"type":"state","phase":"recording","health":"ok","message":"Ready","title":"Sunday 9:00","elapsed":312.4,"sinceStart":302.4,
 "remaining":5087.6,"scheduled":true,"copies":2,"markers":3,"hoursLeft":41.2,"device":"X32","deviceConnected":true,
 "next":{"name":"Sunday 11:00","start":"2026-03-01T16:00:00Z"},
 "channels":[{"name":"Kick","db":-12.3,"clip":false}]}
```

`phase` is `idle`, `waiting`, `recording`, `finishing`, `playing` or `paused`. `waiting` means a recording was requested but nothing is being saved: treat it as an alarm. `elapsed` is the length of the recording, including the pre-recorded seconds. `sinceStart` counts from the moment it was asked for. `remaining`, `hoursLeft`, `next` and `playback` are left out when they do not apply.
