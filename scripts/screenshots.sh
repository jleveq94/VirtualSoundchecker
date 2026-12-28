#!/bin/bash
# Captures each tab of the demo app into dist/screenshots.
set -uo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist/screenshots
for tab in Tracks Recording Mix Setup Schedule Settings; do
    dir=$(mktemp -d)
    python3 - "$dir" "$tab" <<'P'
import json, sys, uuid
names = "Kick In,Kick Out,Snare Top,Snare Btm,Hat,Tom 1,Tom 2,Floor,OH L,OH R,Bass DI,Gtr L,Gtr R,Acoustic,Keys L,Keys R,Tracks L,Tracks R,Click,Lead Vox,BGV 1,BGV 2,BGV 3,Pastor,Host,Amb L,Amb R".split(",")
u = lambda: str(uuid.uuid4()).upper()
setup = {"primaryFolder": sys.argv[1] + "/rec",
  "stereoMix": sys.argv[2] == "Mix", "mixDeviceUID": "demo-console", "deviceUID": "demo-console", "deviceName": "Demo Console",
  "channels": [{"id": u(), "name": n, "input": i + 1, "output": i + 1, "armed": n != "Click", "level": -(i % 5) * 2.5, "pan": [0, 0, -0.4, 0.4][i % 4]} for i, n in enumerate(names)]}
project = sys.argv[1] + "/Sunday Service.vscproject"
if sys.argv[2] != "Mix": json.dump({"kind": "virtual-soundchecker-project", "version": 1, "setup": setup}, open(project, "w"))
json.dump({**setup, "projectPath": project, "remotePort": 18766, "lockWhileRecording": sys.argv[2] == "Recording",
  "schedule": [{"id": u(), "name": "Sunday 9:00", "enabled": True, "weekdays": [1], "startMinute": 530, "stopMinute": 630},
               {"id": u(), "name": "Midweek", "enabled": False, "weekdays": [4], "startMinute": 1130, "stopMinute": 1230}]}, open(sys.argv[1] + "/settings.json", "w"))
P
    open -n --env VSC_DEMO=1 --env VSC_SUPPORT_DIR="$dir" --env VSC_TAB="$(sed -E 's/Recording|Mix/Tracks/' <<<"$tab")" "dist/Virtual Soundchecker.app"
    sleep 5
    say() { printf '%s\n' "$1" | nc -w 1 127.0.0.1 18766 >/dev/null; }
    if [[ $tab == Recording ]]; then say '{"cmd":"record","title":"Sunday 9:00"}'; sleep 8; say '{"cmd":"marker","name":"Welcome"}'; sleep 6; fi
    if [[ $tab == Tracks || $tab == Mix ]]; then
        say '{"cmd":"record","title":"Sunday 9:00"}'; sleep 4; say '{"cmd":"marker","name":"Song 2"}'; sleep 5; say '{"cmd":"marker","name":"Message"}'; sleep 4
        say '{"cmd":"stop"}'; sleep 2; say '{"cmd":"play_latest"}'; sleep 1; [[ $tab == Mix ]] && say '{"cmd":"toggle_loop"}'; sleep 2
    fi
    screencapture -x "dist/screenshots/$tab.png"
    pkill -9 -f -- '--watchdog'; pkill -9 -f 'MacOS/VirtualSoundcheck$'; sleep 1
done
sips -Z 1400 dist/screenshots/*.png >/dev/null
