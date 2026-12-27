#!/bin/bash
# Captures each tab of the demo app into dist/screenshots.
set -uo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist/screenshots
for tab in Tracks Recording Setup; do
    dir=$(mktemp -d)
    python3 - "$dir" <<'P'
import json, sys, uuid
names = "Kick In,Kick Out,Snare Top,Snare Btm,Hat,Tom 1,Tom 2,Floor,OH L,OH R,Bass DI,Gtr L,Gtr R,Acoustic,Keys L,Keys R,Tracks L,Tracks R,Click,Lead Vox,BGV 1,BGV 2,BGV 3,Pastor,Host,Amb L,Amb R".split(",")
u = lambda: str(uuid.uuid4()).upper()
json.dump({"primaryFolder": sys.argv[1] + "/rec", "remotePort": 18766,
  "channels": [{"id": u(), "name": n, "input": i + 1, "output": i + 1, "armed": True} for i, n in enumerate(names)],
  "schedule": [{"id": u(), "name": "Sunday 9:00", "enabled": True, "weekdays": [1], "startMinute": 530, "stopMinute": 630},
               {"id": u(), "name": "Midweek", "enabled": False, "weekdays": [4], "startMinute": 1130, "stopMinute": 1230}]}, open(sys.argv[1] + "/settings.json", "w"))
P
    open -n --env VSC_DEMO=1 --env VSC_SUPPORT_DIR="$dir" --env VSC_TAB="${tab/Recording/Tracks}" "dist/Virtual Soundcheck.app"
    sleep 5
    say() { printf '%s\n' "$1" | nc -w 1 127.0.0.1 18766 >/dev/null; }
    if [[ $tab == Recording ]]; then say '{"cmd":"record","title":"Sunday 9:00"}'; sleep 8; say '{"cmd":"marker","name":"Welcome"}'; sleep 6; fi
    if [[ $tab == Tracks ]]; then
        say '{"cmd":"record","title":"Sunday 9:00"}'; sleep 4; say '{"cmd":"marker","name":"Song 2"}'; sleep 5; say '{"cmd":"marker","name":"Message"}'; sleep 4
        say '{"cmd":"stop"}'; sleep 2; say '{"cmd":"play_latest"}'; sleep 3
    fi
    screencapture -x "dist/screenshots/$tab.png"
    pkill -9 -f -- '--watchdog'; pkill -9 -f 'MacOS/VirtualSoundcheck$'; sleep 1
done
sips -Z 1400 dist/screenshots/*.png >/dev/null
