# Virtual Soundchecker

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/logo/logo-for-dark.png">
  <img src="docs/logo/logo-for-light.png" width="420" alt="Virtual Soundchecker logo">
</picture>

A Mac app that records every channel of your console during a service, then plays it back through the same channels so you can soundcheck without the band. Runs on Apple silicon and Intel Macs, macOS 13 or later.

## Set up

1. Open the app and allow microphone access. macOS treats every audio input as a microphone and delivers silence until you allow it.
2. On **Setup**, choose your console or interface.
3. Click **Add all inputs**. Each channel records from the same-numbered input and plays back to the same-numbered output. Change either from its menu. **Name List…** takes names pasted from a patch sheet.
4. In **Settings**, choose where recordings go and, on a second drive, a **backup copy**.
5. On **Schedule**, add your services. Set the start a few minutes early.

The button at the top right says **All good** or lists what needs attention. Check it before each service.

### Dante Virtual Soundcard

1. Start Dante Virtual Soundcard before opening Setup, and choose enough channels in it. It appears in the device list like any other interface.
2. In Dante Controller, route the console's channels to this Mac. Route this Mac's channels back to the console's Dante inputs for soundcheck.
3. Set the sample rate in Dante Controller, the same as the console. Leave the app's **Sample rate** on **Follow the console**. If you change the app's **Buffer size**, 1024 is a good choice for Dante and USB.
4. Use a wired network connection, not Wi-Fi.

Dante Virtual Soundcard connects even when nothing is routed to it. The app warns you with **No audio arriving** if every channel is completely silent for 10 seconds.

### USB from the console

1. Install the console maker's Mac driver if it has one, then connect the USB cable directly to the Mac rather than through a hub.
2. On the console, send its input channels to the USB outputs, ideally taken before any processing.
3. For soundcheck, switch the console's channel inputs to the USB returns. Many consoles can do this for all channels at once.

## Record and soundcheck

**Tracks** is the main view: one row per channel, with a waveform on the timeline. The **meter bridge** above it shows every input at once.

Every recording also includes the 10 seconds before it was started, so a late press misses nothing. Change or turn off **Pre-record** in Settings.

| Control | What it does |
|---|---|
| **R** | Arms a track. Every armed track records. **Arm All** does them all. |
| **S**, **M** | Solo and mute, for playback only. They never change what is recorded. Command-click **S** for only that track. |
| Space | Play or pause |
| M | Add a marker, while recording or playing |
| Left and right arrows | Previous and next marker |
| 1 to 9 | Go to that marker |
| L | Loop between the markers around the playhead |
| G, H, E | Zoom out, zoom in, show the whole recording |
| Home | Return to the start |

Click the timeline to move the playhead. Double-click the strip above it to add a marker. Drag a marker to move it, double-click to rename it, and right-click to delete it. Drag along the time ruler to loop any stretch. Pinch or Command-scroll to zoom.

Double-click a track name to rename it, drag its number to reorder it, and right-click for colours. **View** sets track height and waveform size. The **marker list** holds a name, a note and a colour for each marker.

**Lock** ignores every click and key until you press Esc, so nobody can bump a control mid-service. Schedules and Companion keep working. Settings can lock the window for you whenever a recording runs, and can record every channel whatever is armed.

When you stop recording, that recording opens on the timeline ready to play. To soundcheck, set the console's channel inputs to the USB, Dante or MADI returns from the Mac and press space. Pressing record always starts a new recording. It never records over an old one.

### Listen without the console

The **To console** menu sends each track back to its own channel, exactly as recorded. Choose a **stereo mix** there instead to hear everything on headphones or speakers. Each track then has a level and pan, which never affect the recording or console playback. Changing the output always pauses playback first.

### Export

**Export** writes a stereo mix, or a file for each track, of the whole recording, the loop, or each marker to the next. Files go to an **Exports** folder inside the recording. Starting a recording cancels an export in progress.

## Projects and templates

A **project** is a file that remembers one console setup, such as Sunday, Youth or a conference. Use the project menu beside the tabs, or the **File** menu.

| Command | What it does |
|---|---|
| **New Project** (Command-N) | Starts with no channels, on the same console. |
| **New from Template** | Starts a new project from a template. |
| **Open Project** (Command-O), **Open Recent** | Switches to another project. You can also double-click the file in Finder. |
| **Save Project** (Command-S), **Save Project As** | Saves the setup. **Not saved** beside the name means the file is behind what you see. |
| **Save as Template** | Keeps the setup for making new projects. |

| Saved in the project | Stays with this Mac |
|---|---|
| Audio device, sample rate, buffer size, file format | Schedule |
| Channels: names, inputs, outputs, arming, level, pan, colour | Backup drive |
| Stereo mix, recordings folder, pre-record | Companion settings |
| Which recording is open | Awake, login and lock settings |

The audio stays in the recordings folder. The project file does not contain it, so copying a project to another Mac does not copy recordings. If a project's recordings folder is not available, the app says so and keeps recording to the current one.

Your current setup is always remembered, saved or not, so quitting or a crash loses nothing. Projects cannot be changed while recording.

## What happens when something goes wrong

| Event | Result |
|---|---|
| The drive is slow or pauses | Up to 15 seconds is held in memory and written when it recovers. |
| The recording drive fails, fills up or is unplugged | Recording continues on the backup. With no backup, a new copy starts on the internal drive, beginning several seconds before the failure, so the audio around it is normally kept too. |
| The console is unplugged or its driver stops | The app reconnects and continues in the same files. The outage becomes silence, so everything after it stays in time. |
| The sample rate changes | The app restores it. If the console insists, recording continues in a new folder. |
| The app crashes or is force-quit | A helper reopens it, repairs the files and resumes recording. |
| Power is lost | Files are readable up to about the last 10 seconds. If the Mac restarts and opens the app, a scheduled service that is still under way resumes. |
| Playback is running when a service starts | Playback stops and recording starts. Playback stays locked while recording. |

Recordings never overwrite existing files, and the app never deletes one.

It cannot record while the Mac is asleep or shut down. Keep it plugged in, leave **Keep this Mac awake** on, turn on **Open at login**, and leave a laptop's lid open.

**Run a full-length rehearsal on your own console and Mac before relying on this for a service.** No automated test covers your particular driver, drive and cabling.

## Files

Each recording is a folder of mono WAV files named by channel, which any DAW opens, plus `session.json` with markers, peaks and the patch, and `waveform.json` for drawing. Files switch to RF64 past 4 GB.

32 channels of 24-bit, 48 kHz audio use about 16.6 GB an hour for each copy.

## Bitfocus Companion

The module is in [`companion/`](companion). In Companion 4, open **Modules**, choose **Import module package** and select the `.tgz` file from the build. Then add a **Virtual Soundchecker** connection. It has ready-made buttons for record, markers, extending a service, playback, channel signal and status.

If Companion runs on another computer, turn on **Allow other computers on the network** in the app and set a passcode. The passcode and commands are not encrypted, so use a trusted network. Anything else that can open a TCP connection can use the same [protocol](docs/REMOTE_PROTOCOL.md).

## Install a build

Each push builds the app on GitHub: open **Actions**, choose the latest run, and download **VirtualSoundchecker-mac** and **companion-module**. Pushing a tag such as `v1.1.0`, or publishing a release with a new tag on GitHub, builds both, names the files after the version and attaches them. The title and notes are filled in from [CHANGELOG.md](CHANGELOG.md) unless you type your own.

These builds are not notarized by Apple. The first time, macOS blocks the app: open **System Settings, Privacy & Security** and choose **Open Anyway**. macOS may also ask for microphone access again after each update. A paid Apple Developer ID removes both; pass it to the build script as `SIGN_IDENTITY` and notarize the result.

The app was first called Virtual Soundcheck. When you move to a build with the new name, quit the old app and delete it from Applications so only one opens at login. Your settings, recordings and Companion buttons carry over.

## Develop

```bash
./scripts/build-app.sh
```

builds `dist/Virtual Soundchecker.app`. It needs Xcode 15 or later. To try the app without hardware, run it with `VSC_DEMO=1`, which adds a 32-channel simulated console:

```bash
open -n --env VSC_DEMO=1 "dist/Virtual Soundchecker.app"
```

| Part | Contents |
|---|---|
| `Sources/CEngine` | Audio callbacks, buffering, WAV writing and reading. C, with no locks or allocation on the audio thread. |
| `Sources/SoundcheckKit` | Supervision, failover, schedule, crash recovery, CoreAudio, remote control. |
| `Sources/VirtualSoundcheck` | The SwiftUI app and the relaunch helper. |
| `companion` | The Companion module. |

Tests: `scripts/test-core.sh` (core, under sanitizers), `swift test` (engine), `scripts/e2e.mjs` (the built app, including a forced crash), `npm test` in `companion`.
