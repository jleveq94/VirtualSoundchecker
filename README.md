# Virtual Soundcheck

A Mac app that records every channel of your console during a service, then plays it back through the same channels so you can soundcheck without the band. Runs on Apple silicon and Intel Macs, macOS 13 or later.

## Set up

1. Open the app and allow microphone access. macOS treats every audio input as a microphone and delivers silence until you allow it.
2. On **Channels**, choose your console or interface.
3. Click **Add all inputs**. Each channel records from the same-numbered input and plays back to the same-numbered output. Change either from its menu. **Name List…** takes names pasted from a patch sheet.
4. In **Settings**, choose where recordings go and, on a second drive, a **backup copy**.
5. On **Schedule**, add your services. Set the start a few minutes early.

The button at the top right says **All good** or lists what needs attention. Check it before each service.

To soundcheck, set the console's channel inputs to the USB, Dante or MADI returns from the Mac, open **Soundcheck**, choose a recording and press play. **Loop** repeats the section between two markers.

## What happens when something goes wrong

| Event | Result |
|---|---|
| The drive is slow or pauses | Up to 15 seconds is held in memory and written when it recovers. |
| The recording drive fails, fills up or is unplugged | Recording continues on the backup. With no backup, a new copy starts on the internal drive. Without a backup, expect to lose a few seconds around the failure. |
| The console is unplugged or its driver stops | The app reconnects and continues in the same files. The outage becomes silence, so everything after it stays in time. |
| The sample rate changes | The app restores it. If the console insists, recording continues in a new folder. |
| The app crashes or is force-quit | A helper reopens it, repairs the files and resumes recording. |
| Power is lost | Files are readable up to about the last 10 seconds. If the Mac restarts and opens the app, a scheduled service that is still under way resumes. |
| Playback is running when a service starts | Playback stops and recording starts. Playback stays locked while recording. |

Recordings never overwrite existing files, and the app never deletes one.

It cannot record while the Mac is asleep or shut down. Keep it plugged in, leave **Keep this Mac awake** on, turn on **Open at login**, and leave a laptop's lid open.

**Run a full-length rehearsal on your own console and Mac before relying on this for a service.** No automated test covers your particular driver, drive and cabling.

## Files

Each recording is a folder of mono WAV files named by channel, which any DAW opens, plus `session.json` with markers, peaks and the patch. Files switch to RF64 past 4 GB.

32 channels of 24-bit, 48 kHz audio use about 16.6 GB an hour for each copy.

## Bitfocus Companion

The module is in [`companion/`](companion). In Companion 4, open **Modules**, choose **Import module package** and select the `.tgz` file from the build. Then add a **Virtual Soundcheck** connection. It has ready-made buttons for record, markers, extending a service, playback, channel signal and status.

If Companion runs on another computer, turn on **Allow other computers on the network** in the app and set a passcode. The passcode and commands are not encrypted, so use a trusted network. Anything else that can open a TCP connection can use the same [protocol](docs/REMOTE_PROTOCOL.md).

## Install a build

Each push builds the app on GitHub: open **Actions**, choose the latest run, and download **VirtualSoundcheck-mac** and **companion-module**. Pushing a tag such as `v1.0.0` publishes both as a release.

These builds are not notarized by Apple. The first time, macOS blocks the app: open **System Settings, Privacy & Security** and choose **Open Anyway**. macOS may also ask for microphone access again after each update. A paid Apple Developer ID removes both; pass it to the build script as `SIGN_IDENTITY` and notarize the result.

## Develop

```bash
./scripts/build-app.sh
```

builds `dist/Virtual Soundcheck.app`. It needs Xcode 15 or later. To try the app without hardware, run it with `VSC_DEMO=1`, which adds a 32-channel simulated console:

```bash
open -n --env VSC_DEMO=1 "dist/Virtual Soundcheck.app"
```

| Part | Contents |
|---|---|
| `Sources/CEngine` | Audio callbacks, buffering, WAV writing and reading. C, with no locks or allocation on the audio thread. |
| `Sources/SoundcheckKit` | Supervision, failover, schedule, crash recovery, CoreAudio, remote control. |
| `Sources/VirtualSoundcheck` | The SwiftUI app and the relaunch helper. |
| `companion` | The Companion module. |

Tests: `scripts/test-core.sh` (core, under sanitizers), `swift test` (engine), `scripts/e2e.mjs` (the built app, including a forced crash), `npm test` in `companion`.
